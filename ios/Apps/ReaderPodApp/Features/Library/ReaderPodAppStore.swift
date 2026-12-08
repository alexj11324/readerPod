import Foundation
import Observation
import ReaderPodCore
import SwiftUI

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
    private static let getStartedDismissedDefaultsKey = "readerpod.getStartedDismissed"
    private static let saveFromPhoneDefaultsKey = "readerpod.hasEnabledSaveFromPhone"
    private static let subscriptionsDefaultsKey = "readerpod.persisted.subscriptions.v1"
    private static let annotationsDefaultsKey = "readerpod.persisted.annotations.v1"
    private static let languagePreferencesDefaultsKey = "readerpod.persisted.languagePreferences.v1"
    private static let currentSeedVersion = 5

    private var isHydratingPersistedState: Bool = true

    public var isAuthenticated: Bool = true
    public var hasCompletedOnboarding: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedOnboarding, forKey: Self.onboardingDefaultsKey)
        }
    }
    public var isProEntitled: Bool = false
    public var trialDaysRemaining: Int = 0
    public var isGetStartedDismissed: Bool = UserDefaults.standard.bool(forKey: "readerpod.getStartedDismissed") {
        didSet {
            UserDefaults.standard.set(isGetStartedDismissed, forKey: Self.getStartedDismissedDefaultsKey)
        }
    }
    public var hasEnabledSaveFromPhone: Bool = UserDefaults.standard.bool(forKey: "readerpod.hasEnabledSaveFromPhone") {
        didSet {
            UserDefaults.standard.set(hasEnabledSaveFromPhone, forKey: Self.saveFromPhoneDefaultsKey)
        }
    }
    public var hasEnabledSaveFromComputer: Bool = false
    private var activeSaveCount: Int = 0
    public var isAddingArticleToastVisible: Bool {
        activeSaveCount > 0
    }
    public var kindleDeliveryEmail: String = "kindle_delivery_uySGUnlw@getreaderpod.app"
    public var userKindleEmail: String = UserDefaults.standard.string(forKey: "readerpod.connections.kindleEmail") ?? "" {
        didSet {
            UserDefaults.standard.set(userKindleEmail, forKey: Self.kindleEmailDefaultsKey)
        }
    }
    public var shuffleSeed: UInt64 = 1

    public var selectedPrimaryTab: PrimaryDestination = .queue
    public var activeReaderDepth: Int = 0
    public var selectedSidebarDestination: SidebarDestination? = .primary(.queue)
    public var selectedArticleID: String? = nil
    /// Incremented whenever background artwork backfill updates `PodcastArtworkCache` so rows refresh immediately.
    public var artworkRevision: Int = 0

    public var previewStyle: ListPreviewStyle = .summary
    public var queueSort: LibrarySortOption = .manual
    public var queueFilter = LibraryFilterCriteria()
    public var inboxFilter = LibraryFilterCriteria()

    public var isPresentingSaveLinkSheet: Bool = false
    public var pendingPaywallNoticeItem: LibraryItemViewModel? = nil
    public var isPresentingProPaywall: Bool = false
    public var isPresentingSubscriptions: Bool = false
    public var isPresentingProfileSheet: Bool = false
    public var isPresentingOnboardingReplay: Bool = false
    public var isPresentingRootAudioSheet: Bool = false
    public var searchQuery: String = ""

    public var items: [LibraryItemViewModel]
    public var subscriptions: [FeedSubscriptionItem] {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistSubscriptions()
        }
    }
    public var isRefreshingFeeds: Bool = false
    public var undoSnapshot: LibraryUndoSnapshot?
    private var undoPreviousAnnotations: [ReaderAnnotation]?
    public var bannerMessage: String?

    // MARK: - 002–007 Feature State (100% Cloud-Driven — Zero Local Pre-Baked Content)
    public var discoverCatalog: [DiscoverSectionModel] = []
    public var isLoadingDiscover: Bool = false
    public var discoverErrorMessage: String? = nil
    public var personalizationEnabled: Bool = true
    public var dismissedDiscoverTargets: [NotInterestedTarget] = []
    public var lastDismissedTarget: NotInterestedTarget? = nil

    public var appearance = ReaderAppearanceSettings()
    public var languagePreferences = LanguageAudioPreferences() {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistLanguagePreferences()
        }
    }
    public var annotations: [ReaderAnnotation] = [] {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistAnnotations()
        }
    }
    public var audioPlayer = AudioPlayerController()
    public var coReaderThreads: [String: [CoReaderMessage]] = [:]
    public var isOfflineMode: Bool = false
    public var pendingJumpLocatorID: String? = nil

    public var newsletterForwardingAddress: String = "reader-a7f2@mail.getreaderpod.app"
    public var lastExportStatusMessage: String? = nil

    private let database: ReaderPodDatabase?
    private let libraryStore: LibraryStore?
    private let apiClient: ReaderPodAPIClient?
    private let syncEngine: OfflineImportSyncEngine?

    public init(
        database: ReaderPodDatabase? = nil,
        seedItems: [LibraryItemViewModel] = [],
        subscriptions: [FeedSubscriptionItem] = [],
        apiBaseURL: URL? = LiveServicesManager.apiBaseURL,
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
        self.subscriptions = subscriptions.isEmpty ? Self.loadPersistedSubscriptions() : subscriptions
        self.annotations = Self.loadPersistedAnnotations()
        if let savedLanguagePrefs = Self.loadPersistedLanguagePreferences() {
            self.languagePreferences = savedLanguagePrefs
        }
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
        normalizePersistedAuthors()
        deduplicateLibraryItems()
        self.isHydratingPersistedState = false
        if apiBaseURL != nil {
            Task { [weak self] in
                await self?.refreshFromCloud()
            }
        }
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
        for item in items {
            try? libraryStore?.deleteItem(id: item.id)
        }
        items = []
        subscriptions = []
        annotations = []
        coReaderThreads = [:]
        selectedArticleID = nil
        UserDefaults.standard.removeObject(forKey: Self.subscriptionsDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.annotationsDefaultsKey)
    }

    private func makeViewModel(from dto: LibraryItemDTO, blocks: [ContentBlock], fallbackSummary: String? = nil) -> LibraryItemViewModel {
        let art = dto.article
        let estMin: Int = {
            if let durationSeconds = art.durationSeconds, durationSeconds > 0 {
                return max(1, Int(ceil(Double(durationSeconds) / 60.0)))
            }
            if art.wordCount > 0 {
                return max(1, Int(ceil(Double(art.wordCount) / 225.0)))
            }
            return 5
        }()
        let rawSummaryText = blocks.first(where: { $0.blockType == "paragraph" })?.plainText
            ?? fallbackSummary
            ?? art.sourceDomain
        let cleanedSummary = rawSummaryText
            .replacing(/^\[[\d:]+\]\s*/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryText = cleanedSummary.isEmpty ? (fallbackSummary ?? art.sourceDomain) : cleanedSummary
        let vm = LibraryItemViewModel(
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
        return normalizeAuthors(for: vm)
    }

    public func refreshFromCloud() async {
        await fetchDiscoverFromCloud()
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
            }
            if !hydrated.isEmpty {
                var merged = items
                for remote in hydrated {
                    let remoteURL = remote.canonicalURL.lowercased()
                    if let idx = merged.firstIndex(where: { $0.id == remote.id || $0.canonicalURL.lowercased() == remoteURL }) {
                        let existing = merged[idx]
                        let isDirtyRemoteX = (remote.sourceDomain.contains("x.com") || remote.sourceDomain.contains("twitter.com"))
                            && (remote.title.hasSuffix(" / X")
                                || remote.authorsDisplay.hasPrefix("http")
                                || remote.authorsDisplay.localizedCaseInsensitiveContains("formerly Twitter")
                                || remote.blocks.first?.mediaRef?.contains("profile_images") == true)
                        let keepLocalContent = isDirtyRemoteX
                            || existing.sourceType == .podcast
                            || existing.sourceType == .youtube
                            || (existing.blocks.count > remote.blocks.count && existing.blocks.count > 3)

                        var updated = remote
                        if keepLocalContent {
                            updated.title = existing.title
                            updated.authors = existing.authors
                            updated.summary = existing.summary
                            updated.blocks = existing.blocks
                            updated.transcriptSegments = existing.transcriptSegments
                            updated.transcriptMetadata = existing.transcriptMetadata
                            updated.estimatedMinutes = existing.estimatedMinutes
                            updated.sourceType = existing.sourceType
                            updated.canonicalURL = existing.canonicalURL
                            updated.accessState = existing.accessState
                            updated.fallbackReason = existing.fallbackReason
                            updated.importStatus = existing.importStatus
                        } else {
                            if updated.blocks.isEmpty && !existing.blocks.isEmpty {
                                updated.blocks = existing.blocks
                            }
                            if updated.transcriptSegments.isEmpty && !existing.transcriptSegments.isEmpty {
                                updated.transcriptSegments = existing.transcriptSegments
                            }
                            if updated.estimatedMinutes <= 5 && existing.estimatedMinutes > updated.estimatedMinutes {
                                updated.estimatedMinutes = existing.estimatedMinutes
                            }
                            if (updated.authors.isEmpty || updated.authorsDisplay.hasPrefix("http")) && !existing.authors.isEmpty {
                                updated.authors = existing.authors
                            }
                        }
                        if updated.blocks.filter({ $0.blockType != "image" }).count >= 5 {
                            updated.accessState = .publicFull
                            updated.fallbackReason = nil
                        }
                        updated.queueOrder = existing.queueOrder
                        updated.savedAt = max(updated.savedAt, existing.savedAt)
                        merged[idx] = updated
                    } else {
                        merged.append(remote)
                    }
                }
                items = merged
                deduplicateLibraryItems()
                for item in items {
                    persist(item, includeContent: !item.blocks.isEmpty)
                }
                await healIncompleteQueueItems()
            }
        } catch {
            // Stay gracefully on local cache when offline or unauthenticated
        }
    }

    public func fetchDiscoverFromCloud() async {
        let baseURL = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/feed")
        isLoadingDiscover = true
        discoverErrorMessage = nil
        defer { isLoadingDiscover = false }

        do {
            var request = URLRequest(url: baseURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 15
            if let token = try? await ClerkAuthTokenProvider().bearerToken(), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                discoverErrorMessage = "Cloud Discover returned an unexpected status."
                return
            }
            let decoded = try JSONDecoder().decode(CloudDiscoverFeedResponse.self, from: data)
            let tones: [EditorialCoverTone] = [.terracotta, .navy, .slate, .sage, .deepInk, .warmPaper]
            var sectionModels: [DiscoverSectionModel] = []
            for section in decoded.sections {
                let key = DiscoverSectionKey(rawValue: section.section_key) ?? .topPicks
                let cards: [DiscoverCardItem] = section.cards.enumerated().map { idx, card in
                    let authorNames = card.authors.map(\.name)
                    let displayAuthor = authorNames.isEmpty ? card.source_name : authorNames.joined(separator: ", ")
                    let parsedDate = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(card.published_at))
                        ?? (try? Date.ISO8601FormatStyle().parse(card.published_at))
                        ?? Date()
                    let topic = card.topics.first?.capitalized ?? card.source_name
                    return DiscoverCardItem(
                        id: card.catalog_item_id,
                        articleID: card.article_id,
                        canonicalURL: card.canonical_url,
                        sourceName: card.source_name,
                        sourceDomain: card.source_domain,
                        authors: authorNames.isEmpty ? [displayAuthor] : authorNames,
                        title: card.title,
                        summary: card.summary,
                        detectedLanguage: card.detected_language ?? "en",
                        translatedTitle: card.translated_title,
                        translatedSummary: card.translated_summary,
                        readingTimeMinutes: max(1, card.reading_time_minutes),
                        coverImageURL: card.cover_image_url,
                        editorialTone: tones[idx % tones.count],
                        topics: card.topics,
                        reasonKind: key == .timelessClassics ? .timelessClassic : .editorialPick,
                        reasonLabel: card.reason?.label ?? topic,
                        publishedAt: parsedDate,
                        blocks: [
                            ContentBlock(
                                locatorID: "blk_0001_summary",
                                position: 0,
                                blockType: "paragraph",
                                plainText: card.summary
                            )
                        ]
                    )
                }
                if !cards.isEmpty {
                    sectionModels.append(DiscoverSectionModel(key: key, items: cards))
                }
            }
            discoverCatalog = sectionModels
        } catch {
            discoverErrorMessage = "Unable to load live Discover feed from server."
        }
    }

    public func replayOnboarding() {
        isPresentingProfileSheet = false
        isPresentingOnboardingReplay = true
    }

    public func flushPendingImports() async -> OfflineFlushReport {
        ingestSharedPendingImports()
        guard let syncEngine else { return OfflineFlushReport() }
        let report = await syncEngine.flushPendingImports()
        if !report.succeeded.isEmpty {
            reloadFromDatabase()
        }
        return report
    }

    /// Immediately drains links saved via Share Extension from the shared App Group SQLite
    /// `pending_import_queue` into the user's Queue while preserving main-app offline sync records.
    @discardableResult
    public func ingestSharedPendingImports() -> Int {
        guard let database else { return 0 }
        let pending = (try? database.fetchPendingImports()) ?? []
        var ingestedCount = 0
        for record in pending where record.savedVia == SavedVia.shareExtension.rawValue {
            guard let parsed = URL(string: record.submittedURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parsed.host, !host.isEmpty else {
                // Purge invalid/poison non-HTTP records so they never loop forever on foreground.
                try? database.deletePendingImport(idempotencyKey: record.idempotencyKey)
                continue
            }
            if let (saved, _) = saveURL(
                record.submittedURL,
                tags: record.tags,
                note: record.note,
                savedVia: .shareExtension,
                silentDuplicateBanner: true
            ) {
                if let idx = items.firstIndex(where: { $0.id == saved.id }) {
                    var updated = items[idx]
                    var needsPersist = false
                    if record.isFavorite && !updated.isFavorite {
                        updated.isFavorite = true
                        needsPersist = true
                    }
                    if record.isArchived && updated.state != .archive {
                        updated.state = .archive
                        needsPersist = true
                    }
                    if needsPersist {
                        items[idx] = updated
                        persist(updated, includeContent: false)
                    }
                }
                try? database.deletePendingImport(idempotencyKey: record.idempotencyKey)
                ingestedCount += 1
            }
        }
        return ingestedCount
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
            if let category = filter.contentCategory, !category.matches(item) { return false }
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
                if UserDefaults.standard.bool(forKey: "readerpod.queue.hasManualOrder") {
                    if lhs.queueOrder != rhs.queueOrder {
                        return lhs.queueOrder < rhs.queueOrder
                    }
                }
                return lhs.savedAt > rhs.savedAt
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
        xSaveMode: XSaveMode? = nil,
        savedVia: SavedVia = .manual,
        silentDuplicateBanner: Bool = false
    ) -> (item: LibraryItemViewModel, deduplicated: Bool)? {
        guard let parsed = normalizedWebURL(from: rawURL),
              let host = parsed.host?.lowercased(),
              !host.isEmpty else {
            bannerMessage = "Enter a valid web URL (e.g. https://example.com/article)."
            return nil
        }

        let normalizedURL = canonicalizeURLString(parsed)
        let cleanTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        let safariExtracted = LiveWebArticleExtractor.consumeAndExtractCapturedSafariHTML(for: parsed)

        if let existingIndex = items.firstIndex(where: { $0.canonicalURL == normalizedURL }) {
            var updated = items[existingIndex]
            let wasInQueue = updated.state == .queue
            var changed = false
            // If a previously archived/inbox article is re-saved, surface it back at the top of Queue.
            if updated.state != .queue {
                updated.state = .queue
                updated.queueOrder = (items.map(\.queueOrder).min() ?? 1000.0) - 100.0
                updated.savedAt = Date()
                changed = true
            }
            for tag in cleanTags where !updated.tags.contains(tag) {
                updated.tags.append(tag)
                changed = true
            }
            if !cleanNote.isEmpty && updated.note != cleanNote {
                updated.note = cleanNote
                changed = true
            }
            if changed {
                items[existingIndex] = updated
                persist(updated, includeContent: false)
            }
            if let safariExtracted {
                applyExtractedWebArticle(safariExtracted, targetID: updated.id, fallbackLocalID: updated.id, showSavedBanner: false)
                let refreshed = items.first(where: { $0.id == updated.id }) ?? updated
                bannerMessage = "Updated from Safari: \(refreshed.title)"
                return (refreshed, true)
            }
            let existingTextBlocks = updated.blocks.filter { $0.blockType != "image" }.count
            let needsReExtract = updated.accessState != .publicFull
                || existingTextBlocks < 2
                || updated.importStatus != "ready"
            if needsReExtract {
                let targetID = updated.id
                Task { [weak self] in
                    guard let self else { return }
                    switch await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed) {
                    case .success(let extracted):
                        self.applyExtractedWebArticle(extracted, targetID: targetID, fallbackLocalID: targetID, showSavedBanner: true)
                    case .failure(let error):
                        self.markExtractionFailed(targetID: targetID, fallbackLocalID: targetID, error: error, showBanner: true)
                    }
                }
            }
            if !silentDuplicateBanner {
                if needsReExtract {
                    bannerMessage = "Re-extracting article in Queue…"
                } else if wasInQueue {
                    bannerMessage = "Already in your Queue."
                } else {
                    bannerMessage = "Already in your library — moved back to Queue."
                }
            }
            return (updated, true)
        }

        let sourceType = detectSourceType(host: host, path: parsed.path, xSaveMode: xSaveMode)
        let isPaywallHandoffHost = LiveWebArticleExtractor.isNonAllowlistedPaywallURL(parsed)
        let nextOrder = (items.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let articleID = UUID().uuidString
        let cleanHost = LiveWebArticleExtractor.cleanPublisherHost(for: host)
        let placeholderText = isPaywallHandoffHost
            ? "Subscriber-only article on \(cleanHost). Continue in Safari with your subscription."
            : "Queued for extraction from \(host). Offline copy will sync automatically."
        let locator = LocatorBuilder.blockLocator(position: 0, plainText: placeholderText)

        let newItem = normalizeAuthors(for: LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: articleID,
            sourceType: sourceType,
            canonicalURL: normalizedURL,
            sourceDomain: host,
            title: LiveWebArticleExtractor.cleanFallbackTitle(for: parsed),
            authors: isPaywallHandoffHost ? [LiveWebArticleExtractor.publisherDisplayName(for: host)] : [],
            summary: placeholderText,
            state: .queue,
            queueOrder: nextOrder,
            isPinned: false,
            isFavorite: false,
            tags: cleanTags,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            accessState: isPaywallHandoffHost ? .paywallPreview : .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: isPaywallHandoffHost ? 1 : 5,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: isPaywallHandoffHost ? [] : [
                ContentBlock(
                    locatorID: locator,
                    position: 0,
                    blockType: "paragraph",
                    plainText: placeholderText
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        ))

        items.insert(newItem, at: 0)
        persist(newItem, includeContent: true)
        let localID = newItem.id
        if let safariExtracted {
            applyExtractedWebArticle(safariExtracted, targetID: localID, fallbackLocalID: localID, showSavedBanner: false)
        }
        activeSaveCount += 1
        let coreXSaveMode: ReaderPodCore.XSaveMode? = xSaveMode.flatMap {
            ReaderPodCore.XSaveMode(rawValue: $0.rawValue)
        }
        if let apiClient {
            Task { [weak self] in
                guard let self else { return }
                defer { self.activeSaveCount = max(0, self.activeSaveCount - 1) }
                do {
                    let response = try await apiClient.importContentUrl(
                        ImportContentRequest(
                            url: normalizedURL,
                            savedVia: savedVia,
                            tags: cleanTags,
                            note: newItem.note,
                            xSaveMode: coreXSaveMode
                        ),
                        idempotencyKey: "ios-save-\(UUID().uuidString)"
                    )
                    let dto = response.libraryItem
                    let content = try? await apiClient.getArticleContent(itemID: dto.id)
                    let backendBlocks = content?.blocks ?? []
                    let backendTextCount = backendBlocks.filter { $0.blockType != "image" }.count
                    let safariTextCount = safariExtracted?.blocks.filter { $0.blockType != "image" }.count ?? 0
                    let useSafariCapture = safariExtracted != nil && safariTextCount >= backendTextCount
                    let existingIdx = self.items.firstIndex(where: { $0.id == localID || $0.id == dto.id })
                    let existingItem = existingIdx.map { self.items[$0] }
                    var synced = self.makeViewModel(
                        from: dto,
                        blocks: backendBlocks.isEmpty ? (existingItem?.blocks ?? newItem.blocks) : backendBlocks,
                        fallbackSummary: existingItem?.summary ?? newItem.summary
                    )
                    if let idx = existingIdx, let existing = existingItem {
                        synced.isFavorite = synced.isFavorite || existing.isFavorite
                        synced.isPinned = synced.isPinned || existing.isPinned
                        synced.state = existing.state == .archive ? .archive : synced.state
                        var seenTags = Set<String>()
                        synced.tags = (synced.tags + existing.tags).filter { seenTags.insert($0).inserted }
                        if !existing.note.isEmpty {
                            synced.note = existing.note
                        }
                        self.items[idx] = synced
                    } else {
                        self.items.insert(synced, at: 0)
                    }
                    if synced.id != localID {
                        try? self.libraryStore?.deleteItem(id: localID)
                    }
                    self.persist(synced, includeContent: true)
                    self.bannerMessage = "Saved: \(synced.title)"

                    if useSafariCapture, let safariExtracted {
                        self.applyExtractedWebArticle(safariExtracted, targetID: synced.id, fallbackLocalID: localID, showSavedBanner: false)
                    } else if backendTextCount < 2 || synced.accessState != .publicFull {
                        switch await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed) {
                        case .success(let extracted):
                            self.applyExtractedWebArticle(extracted, targetID: synced.id, fallbackLocalID: localID, showSavedBanner: true)
                        case .failure(let error):
                            if backendTextCount == 0 {
                                self.markExtractionFailed(targetID: synced.id, fallbackLocalID: localID, error: error, showBanner: true)
                            }
                        }
                    }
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
                    // Backend unavailable or unauthenticated (e.g. 401): extract real article/podcast on-device.
                    if safariExtracted == nil {
                        switch await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed) {
                        case .success(let extracted):
                            self.applyExtractedWebArticle(extracted, targetID: localID, fallbackLocalID: localID, showSavedBanner: true)
                        case .failure(let error):
                            self.markExtractionFailed(targetID: localID, fallbackLocalID: localID, error: error, showBanner: true)
                        }
                    }
                }
            }
        } else {
            if let syncEngine {
                _ = try? syncEngine.enqueueSave(
                    url: normalizedURL,
                    savedVia: .manual,
                    tags: cleanTags,
                    note: newItem.note,
                    xSaveMode: coreXSaveMode
                )
            }
            Task { [weak self] in
                guard let self else { return }
                defer { self.activeSaveCount = max(0, self.activeSaveCount - 1) }
                if safariExtracted == nil {
                    switch await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed) {
                    case .success(let extracted):
                        self.applyExtractedWebArticle(extracted, targetID: localID, fallbackLocalID: localID, showSavedBanner: true)
                    case .failure(let error):
                        self.markExtractionFailed(targetID: localID, fallbackLocalID: localID, error: error, showBanner: true)
                    }
                }
            }
        }
        let resolvedItem = items.first(where: { $0.id == localID }) ?? newItem
        bannerMessage = safariExtracted != nil ? "Saved from Safari: \(resolvedItem.title)" : "Saved to your Queue."
        return (resolvedItem, false)
    }

    /// Automatically re-extracts an item when opened in Reader if it is still holding a queued placeholder,
    /// an empty/stub block list (e.g. tapped from AuthorDetailView index), or a truncated preview snippet,
    /// and resolves raw-domain authors (like `oliverburkeman.com`) via Cloudflare Edge `/v1/entities/resolve`.
    @MainActor
    /// Removes duplicate items that share the same normalized canonical URL or (when non-empty
    /// and non-numeric) the same normalized title — keeping the richest version (most blocks,
    /// real author over generic host domain, longest duration, newest save) and merging flags/tags.
    public func deduplicateLibraryItems() {
        guard items.count > 1 else { return }

        func normalizeURLKey(_ raw: String) -> String {
            guard var components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            if let queryItems = components.queryItems {
                let filtered = queryItems.filter {
                    let name = $0.name.lowercased()
                    return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid" && name != "ref"
                }
                components.queryItems = filtered.isEmpty ? nil : filtered
            }
            let normalized = (components.string ?? raw).lowercased()
            return normalized.hasSuffix("/") ? String(normalized.dropLast()) : normalized
        }

        func normalizeTitleKey(_ raw: String, domain: String, sourceType: SourceType) -> String? {
            let collapsed = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard collapsed.count >= 10 else { return nil }
            if collapsed.hasPrefix("id"), collapsed.dropFirst(2).allSatisfy(\.isNumber) {
                return nil
            }
            if sourceType == .podcast {
                return "podcast::\(collapsed)"
            }
            let normDomain = AuthorDirectory.normalizedDomain(from: domain)
            guard !normDomain.isEmpty else { return nil }
            return "\(normDomain)::\(collapsed)"
        }

        func richnessScore(_ item: LibraryItemViewModel) -> (Int, Int, Int, Int, Int, TimeInterval) {
            let hasSubstantialBlocks = item.blocks.count > 3 ? 1 : 0
            let totalChars = item.blocks.reduce(0) { $0 + $1.plainText.count }
            let authorClean = item.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasRealAuthor = (!authorClean.isEmpty && !authorClean.contains(".")) ? 1 : 0
            return (
                hasSubstantialBlocks,
                item.blocks.count,
                hasRealAuthor,
                totalChars,
                item.estimatedMinutes,
                item.savedAt.timeIntervalSince1970
            )
        }

        var kept: [LibraryItemViewModel] = []
        var urlIndex: [String: Int] = [:]
        var titleIndex: [String: Int] = [:]
        var deletedIDs: [String] = []
        var modifiedWinnerIDs: Set<String> = []

        for candidate in items {
            let urlKey = normalizeURLKey(candidate.canonicalURL)
            let titleKey = normalizeTitleKey(
                candidate.title,
                domain: candidate.sourceDomain,
                sourceType: candidate.sourceType
            )
            let existingIdx = urlIndex[urlKey] ?? (titleKey.flatMap { titleIndex[$0] })

            if let idx = existingIdx {
                let existing = kept[idx]
                let winner: LibraryItemViewModel
                let loser: LibraryItemViewModel
                if richnessScore(candidate) > richnessScore(existing) {
                    winner = candidate
                    loser = existing
                } else {
                    winner = existing
                    loser = candidate
                }
                var merged = winner
                merged.isPinned = winner.isPinned || loser.isPinned
                merged.isFavorite = winner.isFavorite || loser.isFavorite
                merged.progressRatio = max(winner.progressRatio, loser.progressRatio)
                if merged.progressLocatorID == nil { merged.progressLocatorID = loser.progressLocatorID }
                if merged.note.isEmpty && !loser.note.isEmpty { merged.note = loser.note }
                if !loser.tags.isEmpty {
                    var seen = Set<String>()
                    let combined = (winner.tags + loser.tags).filter { seen.insert($0).inserted }
                    merged.tags = combined
                }
                if let art = ArticleEditorialMetadata.heroImageURL(for: loser) {
                    PodcastArtworkCache.store(url: art, itemID: merged.id, canonicalURL: merged.canonicalURL, title: merged.title)
                }
                if selectedArticleID == loser.id {
                    selectedArticleID = merged.id
                }
                kept[idx] = merged
                modifiedWinnerIDs.insert(merged.id)
                deletedIDs.append(loser.id)
                urlIndex[urlKey] = idx
                urlIndex[normalizeURLKey(merged.canonicalURL)] = idx
                if let t = titleKey { titleIndex[t] = idx }
                if let mt = normalizeTitleKey(
                    merged.title,
                    domain: merged.sourceDomain,
                    sourceType: merged.sourceType
                ) {
                    titleIndex[mt] = idx
                }
            } else {
                let newIdx = kept.count
                kept.append(candidate)
                urlIndex[urlKey] = newIdx
                if let t = titleKey { titleIndex[t] = newIdx }
            }
        }

        guard !deletedIDs.isEmpty else { return }
        items = kept
        for id in deletedIDs {
            try? libraryStore?.deleteItem(id: id)
            if let apiClient {
                Task { try? await apiClient.deleteLibraryItem(itemID: id) }
            }
        }
        for winner in kept where modifiedWinnerIDs.contains(winner.id) {
            persist(winner, includeContent: false)
        }
    }

    @MainActor
    /// Automatically self-heals any existing Queue/Inbox items that still have numeric fallback titles
    /// (e.g. `Id1674008350`), `"Queued for extraction..."` placeholders, duplicates, or missing podcast artwork.
    public func healIncompleteQueueItems() async {
        deduplicateLibraryItems()

        let candidates = items.filter { item in
            let hasNumericTitle = item.title.lowercased().hasPrefix("id")
                && item.title.count > 2
                && item.title.dropFirst(2).allSatisfy(\.isNumber)
            let hasPlaceholder = item.blocks.first?.plainText.hasPrefix("Queued for extraction") == true
            let isLegacyXScrape = (item.sourceDomain.contains("x.com") || item.sourceDomain.contains("twitter.com"))
                && (item.title.hasSuffix(" / X")
                    || item.authorsDisplay.hasPrefix("http")
                    || item.authorsDisplay.localizedCaseInsensitiveContains("formerly Twitter")
                    || item.authorsDisplay.lowercased() == "x.com"
                    || item.blocks.first?.mediaRef?.contains("profile_images") == true)
            return hasNumericTitle || hasPlaceholder || item.importStatus == "queued" || isLegacyXScrape
        }
        for candidate in candidates.prefix(6) {
            await ensureExtractedIfPlaceholder(for: candidate.id)
        }

        // Re-run deduplication in case healing a numeric-ID item resolved it to an existing episode
        deduplicateLibraryItems()

        // Backfill real podcast show artwork (`artworkUrl600`) for existing podcast items missing cover art
        let podcastsMissingArtwork = items.filter { item in
            (item.sourceType == .podcast || item.sourceDomain.contains("podcasts.apple.com"))
                && ArticleEditorialMetadata.heroImageURL(for: item) == nil
        }
        var didUpdateArtwork = false
        for pod in podcastsMissingArtwork.prefix(12) {
            if let artworkURL = await LiveWebArticleExtractor.fetchPodcastArtworkURL(
                title: pod.title,
                author: pod.authorsDisplay,
                canonicalURL: pod.canonicalURL
            ) {
                PodcastArtworkCache.store(
                    url: artworkURL,
                    itemID: pod.id,
                    canonicalURL: pod.canonicalURL,
                    title: pod.title
                )
                didUpdateArtwork = true
            }
        }
        // Universal avatar hydration (zero domain whitelists): works for ANY independent site,
        // newsroom, blog, or multi-author platform whose author/publication avatar isn't cached yet.
        let itemsMissingAvatar = items.filter { item in
            item.sourceType != .podcast
                && !item.canonicalURL.isEmpty
                && AuthorAvatarCache.url(itemID: item.id, authorName: item.authorsDisplay) == nil
                && AuthorDirectory.curatedSeedProfile(forDomain: item.sourceDomain)?.avatarURL == nil
        }
        for candidate in itemsMissingAvatar.prefix(8) {
            var resolvedAvatar: URL?
            var resolvedAuthor = candidate.authorsDisplay
            if let remoteProfile = await AuthorDirectory.resolveRemote(
                domain: candidate.sourceDomain,
                sampleTitle: candidate.authorsDisplay
            ), let rawAvatar = remoteProfile.avatarURL, let url = URL(string: rawAvatar) {
                resolvedAvatar = url
                if !remoteProfile.displayName.isEmpty {
                    resolvedAuthor = remoteProfile.displayName
                }
            } else if let url = URL(string: candidate.canonicalURL),
                      let extracted = await LiveWebArticleExtractor.fetchAndExtract(url: url),
                      let avatarURL = extracted.authorAvatarURL {
                resolvedAvatar = avatarURL
                if let firstAuthor = extracted.authors.first, !firstAuthor.isEmpty {
                    resolvedAuthor = firstAuthor
                }
            }
            if let resolvedAvatar {
                AuthorAvatarCache.store(
                    url: resolvedAvatar,
                    itemID: candidate.id,
                    authorName: resolvedAuthor
                )
                didUpdateArtwork = true
            }
        }
        if didUpdateArtwork {
            artworkRevision &+= 1
        }
    }

    public func ensureExtractedIfPlaceholder(for itemID: String) async {
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        let totalTextLength = item.blocks.reduce(0) { $0 + $1.plainText.count }
        let hasSubstantialContent = item.blocks.count > 3 && totalTextLength >= 600
        let hasNumericFallbackTitle = item.title.lowercased().hasPrefix("id")
            && item.title.count > 2
            && item.title.dropFirst(2).allSatisfy(\.isNumber)
        let isLegacyXScrape = (item.sourceDomain.contains("x.com") || item.sourceDomain.contains("twitter.com"))
            && (item.title.hasSuffix(" / X")
                || item.authorsDisplay.hasPrefix("http")
                || item.authorsDisplay.localizedCaseInsensitiveContains("formerly Twitter")
                || item.authorsDisplay.lowercased() == "x.com"
                || item.blocks.first?.mediaRef?.contains("profile_images") == true)
        let isXArticleMissingEmbeddedTweets = (item.sourceDomain.contains("x.com") || item.sourceDomain.contains("twitter.com"))
            && (
                (!item.blocks.contains(where: { $0.blockType == "tweet" })
                    && item.blocks.filter({
                        $0.blockType == "paragraph" && $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(":")
                    }).count >= 2)
                || item.blocks.contains(where: {
                    $0.blockType == "tweet" && (EmbeddedTweetPayload.decode(from: $0.mediaRef)?.schemaVersion ?? 1) < 3
                })
            )
        let hasNoiseAvatarBlock = item.blocks.contains(where: {
            $0.blockType == "image" && ($0.plainText == "作者头像" || $0.plainText.lowercased() == "avatar")
        })
        let isLegacyWeChatScrape = item.sourceDomain.lowercased().contains("weixin.qq.com")
            && (AuthorAvatarCache.url(itemID: item.id, authorName: item.authorsDisplay) == nil
                || hasNoiseAvatarBlock
                || item.blocks.contains(where: { $0.blockType == "paragraph" && $0.plainText.contains(/[\p{Han}]\s+[\p{Han}]/) }))
        let isReadyPaywallHandoff = item.accessState == .paywallPreview && item.importStatus == "ready"
        let needsPodcastTranscript = item.sourceType == .podcast && !hasSubstantialContent
        let needsExtraction = !isReadyPaywallHandoff && (isLegacyXScrape || isXArticleMissingEmbeddedTweets || isLegacyWeChatScrape || hasNoiseAvatarBlock || (!hasSubstantialContent && (
            item.importStatus == "queued"
                || hasNumericFallbackTitle
                || needsPodcastTranscript
                || item.blocks.isEmpty
                || item.blocks.count <= 1
                || totalTextLength < 180
        )))
        if needsExtraction,
           let url = URL(string: item.canonicalURL),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            switch await LiveWebArticleExtractor.fetchAndExtractResult(url: url) {
            case .success(let extracted) where !extracted.blocks.isEmpty || extracted.accessState == .paywallPreview:
                applyExtractedWebArticle(extracted, targetID: itemID, fallbackLocalID: itemID, showSavedBanner: false)
            case .success:
                markExtractionFailed(targetID: itemID, fallbackLocalID: itemID, error: .unreadableContent, showBanner: false)
            case .failure(let error):
                markExtractionFailed(targetID: itemID, fallbackLocalID: itemID, error: error, showBanner: false)
            }
        }

        // If a podcast episode still only has a short iTunes summary, first pull official RSS <podcast:transcript>,
        // and if the feed has none, automatically generate the transcript via Cloud AI STT (never show an error wall).
        if let refreshedPod = items.first(where: { $0.id == itemID }),
           refreshedPod.sourceType == .podcast,
           refreshedPod.blocks.count <= 3 || refreshedPod.blocks.reduce(0, { $0 + $1.plainText.count }) < 600 {
            var transcriptBlocks = await LiveWebArticleExtractor.fetchPodcastTranscriptBySearch(
                title: refreshedPod.title,
                author: refreshedPod.authorsDisplay
            )
            if transcriptBlocks.isEmpty, let audioURL = URL(string: refreshedPod.canonicalURL) {
                let token = try? await ClerkAuthTokenProvider().bearerToken()
                transcriptBlocks = await LiveWebArticleExtractor.transcribeAudioViaCloudSTT(
                    audioURL: audioURL,
                    bearerToken: token
                )
            }
            if !transcriptBlocks.isEmpty,
               let idx = items.firstIndex(where: { $0.id == itemID }) {
                var updated = items[idx]
                updated.blocks = transcriptBlocks
                updated.accessState = .publicFull
                updated.fallbackReason = nil
                items[idx] = updated
                persist(updated, includeContent: true)
            }
        }

        // Also resolve raw-domain authors (e.g. "oliverburkeman.com") via AuthorDirectory + Edge /v1/entities/resolve
        guard let refreshed = items.first(where: { $0.id == itemID }) else { return }
        let rawAuthor = refreshed.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let domain = AuthorDirectory.normalizedDomain(from: refreshed.sourceDomain)
        if !domain.isEmpty,
           rawAuthor.isEmpty || rawAuthor.contains(".") || rawAuthor.caseInsensitiveCompare(domain) == .orderedSame {
            var resolved = AuthorDirectory.profile(forDomain: domain)
            if resolved == nil || resolved?.avatarURL == nil {
                resolved = await AuthorDirectory.resolveRemote(domain: domain, sampleTitle: nil)
            }
            if let resolved, !resolved.displayName.isEmpty,
               let idx = items.firstIndex(where: { $0.id == itemID }) {
                var updated = items[idx]
                updated.authors = [resolved.displayName]
                items[idx] = updated
                persist(updated, includeContent: false)
            }
        }
    }

    private func markExtractionFailed(
        targetID: String,
        fallbackLocalID: String,
        error: ExtractionError,
        showBanner: Bool
    ) {
        guard let idx = items.firstIndex(where: { $0.id == targetID || $0.id == fallbackLocalID }) else {
            return
        }
        var updated = items[idx]
        let reason = error.localizedDescription
        let hasOnlyPlaceholder = updated.blocks.isEmpty
            || (updated.blocks.count <= 1 && (updated.blocks.first?.plainText.hasPrefix("Queued for extraction") == true || updated.blocks.first?.plainText.hasPrefix("Extraction failed") == true))
        guard hasOnlyPlaceholder || updated.importStatus != "ready" else {
            if showBanner {
                bannerMessage = "Couldn't extract article: \(reason)"
            }
            return
        }
        updated.importStatus = "failed"
        updated.fallbackReason = reason
        if hasOnlyPlaceholder {
            let message = "Extraction failed: \(reason) Open the original link in Safari or retry later."
            updated.summary = message
            updated.blocks = [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: message),
                    position: 0,
                    blockType: "paragraph",
                    plainText: message
                )
            ]
        }
        items[idx] = updated
        persist(updated, includeContent: true)
        if showBanner {
            bannerMessage = "Couldn't extract article: \(reason)"
        }
    }

    private func applyExtractedWebArticle(
        _ extracted: ExtractedWebArticle,
        targetID: String,
        fallbackLocalID: String,
        showSavedBanner: Bool = false
    ) {
        guard let idx = items.firstIndex(where: { $0.id == targetID || $0.id == fallbackLocalID }) else {
            return
        }
        var updated = items[idx]
        if !extracted.title.isEmpty {
            updated.title = extracted.title
        }
        if !extracted.authors.isEmpty {
            updated.authors = extracted.authors
        }
        let existingProfile = AuthorDirectory.profile(forDomain: updated.sourceDomain)
        AuthorDirectory.recordDiscovered(
            domain: updated.sourceDomain,
            displayName: extracted.authors.first,
            avatarURL: extracted.authorAvatarURL?.absoluteString,
            feedURL: extracted.discoveredFeedURL?.absoluteString,
            isPersonalSite: existingProfile?.isPersonalSite ?? false
        )
        updated = normalizeAuthors(for: updated)
        if !extracted.summary.isEmpty {
            updated.summary = extracted.summary
        }
        let isPaywallHandoff = extracted.accessState == .paywallPreview
            || extracted.paywallPolicy == "allowlist_handoff"
            || LiveWebArticleExtractor.isNonAllowlistedPaywallHost(updated.sourceDomain)
        let previousTextCount = updated.blocks.filter { $0.blockType != "image" && $0.blockType != "video" }.count
        if isPaywallHandoff {
            updated.blocks = extracted.blocks
            updated.accessState = .paywallPreview
            updated.fallbackReason = nil
        } else {
            if !extracted.blocks.isEmpty {
                updated.blocks = extracted.blocks
                if previousTextCount <= 2 && updated.progressRatio >= 0.95 {
                    updated.progressRatio = 0
                    updated.progressLocatorID = nil
                }
            }
            let extractedTextBlocks = extracted.blocks.filter { $0.blockType != "image" }.count
            if extracted.isPodcast || extractedTextBlocks >= 2 {
                updated.accessState = .publicFull
                updated.fallbackReason = nil
            }
        }
        updated.estimatedMinutes = max(1, extracted.estimatedReadingMinutes)
        if let publishedAt = extracted.publishedAt {
            updated.publishedAt = publishedAt
        }
        updated.importStatus = "ready"
        if extracted.isPodcast, let audioStreamURL = extracted.audioStreamURL {
            updated.sourceType = .podcast
            updated.canonicalURL = audioStreamURL.absoluteString
            if updated.transcriptMetadata == nil {
                updated.transcriptMetadata = TranscriptMetadata(
                    audioLanguage: "en",
                    transcriptLanguage: "en",
                    sourceKind: .rssTranscript,
                    isTranslatedTrack: false
                )
            }
        }
        if let authorAvatarURL = extracted.authorAvatarURL {
            AuthorAvatarCache.store(
                url: authorAvatarURL,
                itemID: updated.id,
                authorName: updated.authorsDisplay
            )
            artworkRevision &+= 1
        }
        if let heroImageURL = extracted.heroImageURL ?? extracted.authorAvatarURL {
            PodcastArtworkCache.store(
                url: heroImageURL,
                itemID: updated.id,
                canonicalURL: updated.canonicalURL,
                title: updated.title
            )
            artworkRevision &+= 1
        }
        items[idx] = updated
        persist(updated, includeContent: true)
        deduplicateLibraryItems()
        if showSavedBanner {
            bannerMessage = "Saved: \(updated.title)"
        }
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
        let removedArticleID = items.first(where: { $0.id == id })?.articleID
        items.removeAll { $0.id == id }
        annotations.removeAll { $0.itemID == id || (removedArticleID != nil && $0.articleID == removedArticleID) }
        if selectedArticleID == id {
            selectedArticleID = nil
        }
        try? libraryStore?.deleteItem(id: id)
    }

    public func reorderQueueItems(visibleIDs: [String], from source: IndexSet, to destination: Int) {
        UserDefaults.standard.set(true, forKey: "readerpod.queue.hasManualOrder")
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

    public func setReadStatus(itemID: String, isRead: Bool) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        recordUndo(actionLabel: isRead ? "Marked as read" : "Marked as unread")
        let newRatio = isRead ? 1.0 : 0.0
        let newLocator = isRead ? items[index].blocks.last?.locatorID : nil
        items[index].progressRatio = newRatio
        items[index].progressLocatorID = newLocator
        _ = try? libraryStore?.updateProgress(
            itemID: itemID,
            locatorID: newLocator ?? "",
            ratio: newRatio
        )
        persist(items[index], includeContent: false)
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
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Archived \(label)")
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .archive
        }
        _ = try? libraryStore?.performBulkAction(.archive, itemIDs: Array(ids))
    }

    public func bulkMoveToQueue(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Queued \(label)")
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .queue
        }
        _ = try? libraryStore?.performBulkAction(.queue, itemIDs: Array(ids))
    }

    public func bulkAddTag(_ tag: String, to ids: Set<String>) {
        let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ids.isEmpty, !normalized.isEmpty else { return }
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Tagged \(label) with #\(normalized)")
        for idx in items.indices where ids.contains(items[idx].id) {
            if !items[idx].tags.contains(normalized) {
                items[idx].tags.append(normalized)
            }
        }
        _ = try? libraryStore?.performBulkAction(.addTags([normalized]), itemIDs: Array(ids))
    }

    public func bulkDelete(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Deleted \(label)")
        let removedArticleIDs = Set(items.filter { ids.contains($0.id) }.map(\.articleID))
        items.removeAll { ids.contains($0.id) }
        annotations.removeAll { ids.contains($0.itemID) || removedArticleIDs.contains($0.articleID) }
        if let selected = selectedArticleID, ids.contains(selected) {
            selectedArticleID = nil
        }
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
        if let previousAnnotations = undoPreviousAnnotations {
            annotations = previousAnnotations
        }
        undoSnapshot = nil
        undoPreviousAnnotations = nil
        persistAllToLocalDatabase(includeContent: true)
    }

    public func dismissUndo() {
        undoSnapshot = nil
        undoPreviousAnnotations = nil
    }

    // MARK: - RSS Subscriptions & Live Feed Fetching

    public func subscribeFeed(urlString: String, title: String? = nil) -> Bool {
        guard let url = normalizedWebURL(from: urlString),
              let host = url.host?.lowercased() else {
            bannerMessage = "Enter a valid feed URL."
            return false
        }
        let normalizedFeedURL = url.absoluteString
        let cleanHost = host.replacingOccurrences(of: "www.", with: "")
        let customTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? cleanHost

        let subscriptionID: String
        if let existing = subscriptions.first(where: { $0.feedURL.caseInsensitiveCompare(normalizedFeedURL) == .orderedSame }) {
            subscriptionID = existing.id
        } else {
            let newSub = FeedSubscriptionItem(
                feedURL: normalizedFeedURL,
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
                feedURL: normalizedFeedURL,
                fallbackDomain: cleanHost,
                fallbackTitle: resolvedTitle,
                allowTitleUpdate: usedHostAsTitle
            )
            if let apiClient = self.apiClient {
                _ = try? await apiClient.subscribeFeed(feedURL: normalizedFeedURL)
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
            bannerMessage = "Couldn't fetch feed: \(error.localizedDescription)"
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

            let newItem = normalizeAuthors(for: LibraryItemViewModel(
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
            ))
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
            "art-pg-writes-and-write-nots",
            "art-matuschak-books",
            "art-quanta-world-models",
            "art-aeon-deep-attention",
            "art-burkeman-river",
            "art-willison-llms",
            "art-stratechery-ai"
        ]
        let savedSeedVersion = UserDefaults.standard.integer(forKey: Self.seedVersionKey)
        let hasLegacyStubs = persisted.contains { legacyStubArticleIDs.contains($0.articleID) }

        if savedSeedVersion < Self.currentSeedVersion || hasLegacyStubs {
            // Purge all local pre-baked seed articles; keep ONLY real user-saved / server-synced items.
            let userSaved = persisted.filter { record in
                !legacyStubArticleIDs.contains(record.articleID)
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
            if !seedItems.isEmpty {
                persistAllToLocalDatabase(includeContent: true)
            }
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
        normalizePersistedAuthors()
    }

    private func normalizeAuthors(for item: LibraryItemViewModel) -> LibraryItemViewModel {
        let normalizedDomain = AuthorDirectory.normalizedDomain(from: item.sourceDomain)
        guard !normalizedDomain.isEmpty else { return item }

        let cleanedAuthors = item.authors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let matchesRawDomain = cleanedAuthors.count == 1
            && AuthorDirectory.normalizedDomain(from: cleanedAuthors[0]) == normalizedDomain

        guard cleanedAuthors.isEmpty || matchesRawDomain,
              let resolvedName = AuthorDirectory.profile(forDomain: item.sourceDomain)?.displayName,
              !resolvedName.isEmpty,
              AuthorDirectory.normalizedDomain(from: resolvedName) != normalizedDomain else {
            return item
        }

        var updated = item
        updated.authors = [resolvedName]
        return updated
    }

    private func normalizePersistedAuthors() {
        for idx in items.indices {
            let normalized = normalizeAuthors(for: items[idx])
            if normalized.authors != items[idx].authors {
                items[idx] = normalized
                persist(normalized)
            }
        }
    }

    private func recordUndo(actionLabel: String) {
        undoSnapshot = LibraryUndoSnapshot(actionLabel: actionLabel, previousItems: items)
        undoPreviousAnnotations = annotations
    }

    internal func persistImportedItem(_ item: LibraryItemViewModel, includeContent: Bool = true) {
        persist(item, includeContent: includeContent)
    }

    func persist(_ item: LibraryItemViewModel, includeContent: Bool = false) {
        guard let store = libraryStore else { return }
        var record = item.toLocalRecord
        let blocksWordCount = item.blocks.reduce(0) { count, block in
            guard block.blockType != "image" else { return count }
            return count + block.plainText.split(whereSeparator: \.isWhitespace).count
        }
        if item.sourceType == .podcast || item.sourceType == .youtube {
            record.durationSeconds = max(60, item.estimatedMinutes * 60)
            record.wordCount = max(blocksWordCount, item.estimatedMinutes * 225)
        } else {
            record.wordCount = max(blocksWordCount, item.estimatedMinutes * 225)
        }
        try? store.upsert(record)
        if includeContent {
            if !item.blocks.isEmpty {
                try? store.saveContentBlocks(articleID: item.articleID, blocks: item.blocks)
            }
            if !item.transcriptSegments.isEmpty {
                try? store.saveTranscriptSegments(articleID: item.articleID, segments: item.transcriptSegments)
            }
        }
    }

    private func persistSubscriptions() {
        let dtos = subscriptions.map(PersistedSubscriptionDTO.init(from:))
        if let data = try? JSONEncoder().encode(dtos) {
            UserDefaults.standard.set(data, forKey: Self.subscriptionsDefaultsKey)
        }
    }

    private static func loadPersistedSubscriptions() -> [FeedSubscriptionItem] {
        guard let data = UserDefaults.standard.data(forKey: subscriptionsDefaultsKey),
              let dtos = try? JSONDecoder().decode([PersistedSubscriptionDTO].self, from: data) else {
            return []
        }
        return dtos.map { $0.toModel() }
    }

    private func persistAnnotations() {
        let dtos = annotations.map(PersistedAnnotationDTO.init(from:))
        if let data = try? JSONEncoder().encode(dtos) {
            UserDefaults.standard.set(data, forKey: Self.annotationsDefaultsKey)
        }
    }

    private static func loadPersistedAnnotations() -> [ReaderAnnotation] {
        guard let data = UserDefaults.standard.data(forKey: annotationsDefaultsKey),
              let dtos = try? JSONDecoder().decode([PersistedAnnotationDTO].self, from: data) else {
            return []
        }
        return dtos.map { $0.toModel() }
    }

    private func persistAllToLocalDatabase(includeContent: Bool = false) {
        for item in items {
            persist(item, includeContent: includeContent)
        }
    }

    private func persistLanguagePreferences() {
        let dto = PersistedLanguagePreferencesDTO(from: languagePreferences)
        if let data = try? JSONEncoder().encode(dto) {
            UserDefaults.standard.set(data, forKey: Self.languagePreferencesDefaultsKey)
        }
    }

    private static func loadPersistedLanguagePreferences() -> LanguageAudioPreferences? {
        guard let data = UserDefaults.standard.data(forKey: languagePreferencesDefaultsKey),
              let dto = try? JSONDecoder().decode(PersistedLanguagePreferencesDTO.self, from: data) else {
            return nil
        }
        return dto.toModel()
    }

    private func normalizedWebURL(from rawURL: String) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            candidate = "https://\(trimmed)"
        }
        guard let parsed = URL(string: candidate),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased(),
              !host.isEmpty,
              host.contains("."),
              !host.hasPrefix("."),
              !host.hasSuffix(".") else {
            return nil
        }
        return parsed
    }

    private func canonicalizeURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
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
        let lowerPath = path.lowercased()
        if lowerPath.hasSuffix(".mp3") || lowerPath.hasSuffix(".m4a") || lowerPath.hasSuffix(".wav") || lowerPath.hasSuffix(".aac") {
            return .podcast
        }
        return .web
    }
}


// MARK: - Live Cloud Discover Feed DTOs (`GET /v1/discover/feed`)

private struct CloudDiscoverFeedResponse: Decodable {
    let personalization_state: String?
    let sections: [CloudDiscoverSectionDTO]
}

private struct CloudDiscoverSectionDTO: Decodable {
    let section_key: String
    let title: String
    let subtitle: String?
    let cards: [CloudDiscoverCardDTO]
}

private struct CloudDiscoverCardDTO: Decodable {
    let catalog_item_id: String
    let article_id: String
    let canonical_url: String
    let title: String
    let summary: String
    let detected_language: String?
    let translated_title: String?
    let translated_summary: String?
    let authors: [CloudDiscoverAuthorDTO]
    let source_name: String
    let source_domain: String
    let cover_image_url: String?
    let topics: [String]
    let reading_time_minutes: Int
    let published_at: String
    let reason: CloudDiscoverReasonDTO?
}

private struct CloudDiscoverAuthorDTO: Decodable {
    let name: String
}

private struct CloudDiscoverReasonDTO: Decodable {
    let label: String
}

// MARK: - UserDefaults Persistence DTOs

private struct PersistedSubscriptionDTO: Codable {
    let id: String
    let feedURL: String
    let title: String
    let siteDomain: String
    let statusRaw: String
    let lastErrorCode: String?
    let consecutiveFailures: Int
    let unreadInboxCount: Int

    init(from item: FeedSubscriptionItem) {
        self.id = item.id
        self.feedURL = item.feedURL
        self.title = item.title
        self.siteDomain = item.siteDomain
        self.statusRaw = item.status.rawValue
        self.lastErrorCode = item.lastErrorCode
        self.consecutiveFailures = item.consecutiveFailures
        self.unreadInboxCount = item.unreadInboxCount
    }

    func toModel() -> FeedSubscriptionItem {
        FeedSubscriptionItem(
            id: id,
            feedURL: feedURL,
            title: title,
            siteDomain: siteDomain,
            status: FeedSubscriptionStatus(rawValue: statusRaw) ?? .active,
            lastErrorCode: lastErrorCode,
            consecutiveFailures: consecutiveFailures,
            unreadInboxCount: unreadInboxCount
        )
    }
}

private struct PersistedAnnotationDTO: Codable {
    let id: String
    let itemID: String
    let articleID: String
    let articleTitle: String
    let sourceDomain: String
    let locatorID: String
    let quotedText: String
    let noteBody: String
    let colorRaw: String
    let viewLanguage: String
    let createdAt: Date
    let updatedAt: Date

    init(from item: ReaderAnnotation) {
        self.id = item.id
        self.itemID = item.itemID
        self.articleID = item.articleID
        self.articleTitle = item.articleTitle
        self.sourceDomain = item.sourceDomain
        self.locatorID = item.locatorID
        self.quotedText = item.quotedText
        self.noteBody = item.noteBody
        self.colorRaw = item.color.rawValue
        self.viewLanguage = item.viewLanguage
        self.createdAt = item.createdAt
        self.updatedAt = item.updatedAt
    }

    func toModel() -> ReaderAnnotation {
        ReaderAnnotation(
            id: id,
            itemID: itemID,
            articleID: articleID,
            articleTitle: articleTitle,
            sourceDomain: sourceDomain,
            locatorID: locatorID,
            quotedText: quotedText,
            noteBody: noteBody,
            color: HighlightColor(rawValue: colorRaw) ?? .yellow,
            viewLanguage: viewLanguage,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

private struct PersistedLanguagePreferencesDTO: Codable {
    let preferredReadLanguageRaw: String
    let autoTranslateArticles: Bool
    let translateDiscoverCards: Bool
    let ttsFollowsReadingLanguage: Bool
    let preferredAudioLanguageRaw: String

    init(from prefs: LanguageAudioPreferences) {
        self.preferredReadLanguageRaw = prefs.preferredReadLanguage.rawValue
        self.autoTranslateArticles = prefs.autoTranslateArticles
        self.translateDiscoverCards = prefs.translateDiscoverCards
        self.ttsFollowsReadingLanguage = prefs.ttsFollowsReadingLanguage
        self.preferredAudioLanguageRaw = prefs.preferredAudioLanguage.rawValue
    }

    func toModel() -> LanguageAudioPreferences {
        var prefs = LanguageAudioPreferences()
        prefs.preferredReadLanguage = SupportedLanguage(rawValue: preferredReadLanguageRaw) ?? .zhHans
        prefs.autoTranslateArticles = autoTranslateArticles
        prefs.translateDiscoverCards = translateDiscoverCards
        prefs.ttsFollowsReadingLanguage = ttsFollowsReadingLanguage
        prefs.preferredAudioLanguage = SupportedLanguage(rawValue: preferredAudioLanguageRaw) ?? .zhHans
        return prefs
    }
}

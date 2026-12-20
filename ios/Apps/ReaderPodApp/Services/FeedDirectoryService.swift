import Foundation
import Observation
import OSLog
import ReaderPodCore

// MARK: - Canonical Discovery Categories

public enum FeedDirectoryCategory: String, CaseIterable, Identifiable, Sendable {
    case popular = "popular"
    case writers = "writers"
    case aiTech = "ai-tech"
    case engineering = "engineering"
    case science = "science"
    case finance = "finance"
    case design = "design"
    case news = "news"
    case culture = "culture"
    case podcasts = "podcasts"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .popular: return String(localized: "Popular")
        case .aiTech: return String(localized: "AI & Tech")
        case .engineering: return String(localized: "Engineering")
        case .science: return String(localized: "Science")
        case .finance: return String(localized: "Finance")
        case .design: return String(localized: "Design")
        case .news: return String(localized: "News")
        case .culture: return String(localized: "Culture")
        case .podcasts: return String(localized: "Podcasts")
        case .writers: return String(localized: "Writers")
        }
    }

    public var systemImage: String {
        switch self {
        case .popular: return "flame"
        case .aiTech: return "cpu"
        case .engineering: return "chevron.left.forwardslash.chevron.right"
        case .science: return "atom"
        case .finance: return "chart.line.uptrend.xyaxis"
        case .design: return "paintpalette"
        case .news: return "newspaper"
        case .culture: return "book"
        case .podcasts: return "waveform"
        case .writers: return "person.2"
        }
    }

    /// Maps backend category aliases cleanly so both `"popular"`/`"trending"` and `"tech"`/`"ai-tech"` match seamlessly.
    public func matches(categorySlug raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch self {
        case .popular:
            return lower == "popular" || lower == "trending" || lower == "featured"
        case .aiTech:
            return lower == "ai-tech" || lower == "ai" || lower == "tech" || lower == "technology"
        case .engineering:
            return lower == "engineering" || lower == "programming" || lower == "dev" || lower == "developer"
        case .science:
            return lower == "science" || lower == "research"
        case .finance:
            return lower == "finance" || lower == "business" || lower == "economics"
        case .design:
            return lower == "design" || lower == "product" || lower == "ux"
        case .news:
            return lower == "news" || lower == "world"
        case .culture:
            return lower == "culture" || lower == "essays" || lower == "humanities"
        case .podcasts:
            return lower == "podcasts" || lower == "podcast" || lower == "audio"
        case .writers:
            return lower == "writers" || lower == "writer" || lower == "blogs" || lower == "newsletter"
        }
    }
}

// MARK: - Dynamic Writer Grouping & Honest Offline State Models

public struct DynamicWriterGroup: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let writers: [FeedDirectoryItemDTO]

    public init(id: String, title: String, writers: [FeedDirectoryItemDTO]) {
        self.id = id
        self.title = title
        self.writers = writers
    }
}

public enum FeedDirectoryLoadError: Equatable, Sendable {
    case offline
    case unavailable
}

/// Bounded JSON envelope persisted in Application Support (`feed_directory_last_refresh_v2.json` —
/// NEVER `UserDefaults`, per AGENTS.md D3) storing the user's most recent live directory refreshes.
public struct FeedDirectoryLastRefreshCache: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2
    public static let maxSnapshots = 6
    public static let maxCacheBytes = 2 * 1024 * 1024

    public struct Entry: Codable, Equatable, Sendable {
        public let langsKey: String
        public let cachedAt: Date
        public let response: FeedDirectoryResponseDTO

        public init(langsKey: String, cachedAt: Date, response: FeedDirectoryResponseDTO) {
            self.langsKey = langsKey
            self.cachedAt = cachedAt
            self.response = response
        }
    }

    public let schemaVersion: Int
    public let lastLangsKey: String
    public let entries: [Entry]

    public init(schemaVersion: Int = currentSchemaVersion, lastLangsKey: String, entries: [Entry]) {
        self.schemaVersion = schemaVersion
        self.lastLangsKey = lastLangsKey
        self.entries = entries
    }
}

// MARK: - Live Provenance Formatting Helper

extension FeedDirectoryItemDTO {
    /// Subtle, truthful provenance caption (e.g. `"Apple Podcasts #2 · 4 posts this week"`,
    /// `"HN Top"`, or `"4 posts this week"`). Returns `nil` when no real provenance exists —
    /// never fabricates ranks or counts.
    public var provenanceMetadataLine: String? {
        var parts: [String] = []
        if let badge = sourceBadge?.trimmingCharacters(in: .whitespacesAndNewlines), !badge.isEmpty {
            parts.append(badge)
        }
        if let count = recentPosts7d, count > 0 {
            parts.append(String(localized: "\(count) posts this week"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Canonical batch avatar lookup descriptor for dynamic writer cards and lists.
    public var writerBatchLookupItem: AuthorBatchLookupItem {
        AuthorBatchLookupItem(
            authorID: canonicalAuthorID,
            domain: siteDomain,
            authorName: title
        )
    }
}

// MARK: - FeedDirectoryService (100% Live Edge + Honest 2-State Application Support Disk Cache)

/// Loads ReaderPod's live dynamic multi-language RSS, Writers, Podcasts, and Topic Starter Packs
/// directory from Cloudflare Edge (`GET /v1/feeds/directory?langs=...`) and performs live URL/keyword
/// auto-discovery (`POST /v1/feeds/resolve`) strictly via `LiveServicesManager.dataForProductRead`
/// (AGENTS.md D6 — zero bare `URLSession.shared`, zero hardcoded static publication catalogs — D9).
///
/// Honest 2-State Offline Behavior:
/// - **State A (Has Last-Refresh Disk Cache)**: Persists every successful live response into a bounded
///   JSON file inside Application Support (`feed_directory_last_refresh_v2.json`, <= 2 MiB, never
///   `UserDefaults` — D3). When offline or when refresh fails, displays the user's last refreshed real
///   results with an honest offline indicator and zero fake static items.
/// - **State B (Cold Start Offline — No Disk Cache Yet)**: Keeps `items`/`writers`/`starterPacks`
///   empty and surfaces `isColdStartUnavailable == true` so UI renders an Apple-native
///   `ContentUnavailableView` with a crisp Try Again action.
@Observable
@MainActor
public final class FeedDirectoryService {
    public static let shared = FeedDirectoryService()

    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private nonisolated static let logger = Logger(subsystem: "app.readerpod.ios", category: "FeedDirectoryService")
    internal nonisolated static let cacheFileName = "feed_directory_last_refresh_v2.json"
    private nonisolated static let legacyCacheFileName = "feed-directory-cache-v1.json"
    private static let cacheTTL: TimeInterval = 15 * 60

    /// Minimum number of genuine authoritative items required to surface `"Popular"` (strict 宁缺毋滥).
    public nonisolated static let minimumAuthoritativePopularCount = 3

    public private(set) var items: [FeedDirectoryItemDTO] = []
    public private(set) var writers: [FeedDirectoryItemDTO] = []
    public private(set) var routeBuilders: [PlatformRouteBuilderDTO] = []
    public private(set) var starterPacks: [FeedStarterPackDTO] = []
    public private(set) var availableLanguages: [FeedDirectoryLanguageCountDTO] = []
    public private(set) var rsshubEnabled: Bool = false
    public private(set) var generatedAt: String? = nil
    public private(set) var lastRefreshedAt: Date? = nil
    public private(set) var isLoadingDirectory: Bool = false
    public private(set) var isLoadedFromEdge: Bool = false
    public private(set) var hasLoadedDiskCache: Bool = false
    public private(set) var staleNoticeCategory: AppNetworkErrorCategory? = nil
    public private(set) var lastErrorCategory: AppNetworkErrorCategory? = nil

    public var lastLoadError: FeedDirectoryLoadError? {
        guard let lastErrorCategory, lastErrorCategory.shouldPresentToUser else { return nil }
        return lastErrorCategory == .offline ? .offline : .unavailable
    }

    private let customCacheFileURL: URL?
    private let configLoader: @Sendable () -> FeedDirectoryConfigDTO?
    private let customDataLoader: DataLoader?

    private var cachedEnvelope: FeedDirectoryLastRefreshCache? = nil
    private var didAttemptInitialDiskLoad: Bool = false
    private var lastFetchedLangsKey: String? = nil
    private var lastEdgeFetchAt: Date? = nil
    private var lastPodcastFetchKey: String? = nil
    private var lastPodcastFetchAt: Date? = nil
    private var activeFetchLangsKey: String? = nil
    private var fetchGeneration: UInt64 = 0

    public var hasAnyLoadedContent: Bool {
        !items.isEmpty || !writers.isEmpty
    }

    /// True when the directory has no live or cached content and a live fetch failed (State B).
    public var isColdStartUnavailable: Bool {
        !isLoadingDirectory && !hasAnyLoadedContent && !isLoadedFromEdge && (lastErrorCategory?.shouldPresentToUser == true)
    }

    internal init(
        cacheFileURL: URL? = nil,
        configLoader: (@Sendable () -> FeedDirectoryConfigDTO?)? = nil,
        customDataLoader: DataLoader? = nil
    ) {
        self.customCacheFileURL = cacheFileURL
        self.configLoader = configLoader ?? { Self.loadBundledConfig() }
        self.customDataLoader = customDataLoader
    }

    /// Canonical deterministic key for a requested language filter (`"all"`, `"en"`, `"zh-Hans,en"`, etc.).
    public nonisolated static func canonicalLangsKey(for languages: [String]?) -> String {
        guard let languages, !languages.isEmpty else { return "all" }
        var seen = Set<String>()
        var normalized: [String] = []
        for raw in languages {
            let code = LanguagePreferences.normalizeLanguageCode(raw)
            guard !code.isEmpty, code != "und", seen.insert(code).inserted else { continue }
            normalized.append(code)
        }
        return normalized.isEmpty ? "all" : normalized.joined(separator: ",")
    }

    /// Loads last-refresh disk cache (State A) off-MainActor if present, then refreshes live from Edge
    /// `GET /v1/feeds/directory?langs=<active>` enforcing strict content-language isolation.
    public func loadDirectoryIfNeeded(
        languages: [String]? = nil,
        forceRefresh: Bool = false,
        isDeviceOffline: Bool? = nil
    ) async {
        let langsKey = Self.canonicalLangsKey(for: languages)
        let targetCacheURL = resolvedCacheFileURL()
        let deviceOffline = isDeviceOffline ?? ReaderPodAppStore.current?.isOfflineMode ?? false

        if !didAttemptInitialDiskLoad {
            didAttemptInitialDiskLoad = true
            let localLoad = await Self.loadDiskCacheAndConfig(
                cacheFileURL: targetCacheURL,
                configLoader: configLoader
            )
            if routeBuilders.isEmpty, let configBuilders = localLoad.config?.routeBuilders, !configBuilders.isEmpty {
                routeBuilders = configBuilders
            }
            if let envelope = localLoad.cache {
                cachedEnvelope = envelope
                applyMatchingCachedSnapshot(from: envelope, languages: languages, langsKey: langsKey)
            }
        } else if lastFetchedLangsKey != langsKey, let envelope = cachedEnvelope {
            applyMatchingCachedSnapshot(from: envelope, languages: languages, langsKey: langsKey)
        }

        if !forceRefresh,
           isLoadedFromEdge,
           lastFetchedLangsKey == langsKey,
           let lastFetch = lastEdgeFetchAt,
           Date().timeIntervalSince(lastFetch) < Self.cacheTTL {
            return
        }

        if isLoadingDirectory && activeFetchLangsKey == langsKey && !forceRefresh {
            return
        }

        fetchGeneration &+= 1
        let myGeneration = fetchGeneration
        activeFetchLangsKey = langsKey
        isLoadingDirectory = true
        defer {
            if fetchGeneration == myGeneration {
                isLoadingDirectory = false
                activeFetchLangsKey = nil
            }
        }

        do {
            let responseData = try await fetchDirectoryPayload(
                langsKey: langsKey,
                category: "all",
                limit: 200,
                timeoutInterval: forceRefresh ? 10 : 12
            )
            guard !Task.isCancelled, fetchGeneration == myGeneration else { return }

            let decoded = try JSONDecoder().decode(FeedDirectoryResponseDTO.self, from: responseData)
            let now = Date()
            applySnapshot(decoded, fromEdge: true, refreshedAt: now)
            lastFetchedLangsKey = langsKey
            lastEdgeFetchAt = now
            lastErrorCategory = nil
            staleNoticeCategory = nil

            let updatedEnvelope = Self.mergingSnapshot(
                decoded,
                langsKey: langsKey,
                cachedAt: now,
                into: cachedEnvelope
            )
            cachedEnvelope = updatedEnvelope
            hasLoadedDiskCache = true

            // detached-justification: offload bounded Application Support JSON cache write strictly off MainActor.
            Task.detached(priority: .utility) {
                Self.writeDiskCache(updatedEnvelope, to: targetCacheURL)
                Self.removeLegacyCachesFileIfPresent()
            }
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, fetchGeneration == myGeneration else { return }
            let category = AppNetworkErrorCategory.classify(error, isDeviceOffline: deviceOffline)
            guard category.shouldPresentToUser else { return }
            lastErrorCategory = category
            if let envelope = cachedEnvelope {
                applyMatchingCachedSnapshot(from: envelope, languages: languages, langsKey: langsKey)
            }
            staleNoticeCategory = hasAnyLoadedContent ? category : nil
            Self.logger.debug("Edge /v1/feeds/directory fetch failed (\(String(describing: category), privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Optionally fetches live podcast rankings (`GET /v1/feeds/directory?category=podcasts&langs=...`)
    /// strictly isolated to `languages` and merges them into the live directory without foreign leakage.
    public func loadPodcastsIfNeeded(languages: [String]?) async {
        let langsKey = Self.canonicalLangsKey(for: languages)
        if lastPodcastFetchKey == langsKey,
           let lastFetch = lastPodcastFetchAt,
           Date().timeIntervalSince(lastFetch) < Self.cacheTTL {
            return
        }

        do {
            let data = try await fetchDirectoryPayload(
                langsKey: langsKey,
                category: FeedDirectoryCategory.podcasts.rawValue,
                limit: 30
            )
            guard !Task.isCancelled else { return }

            let decoded = try JSONDecoder().decode(FeedDirectoryResponseDTO.self, from: data)
            lastPodcastFetchKey = langsKey
            lastPodcastFetchAt = Date()
            guard !decoded.items.isEmpty else { return }

            let allowedLangSet: Set<String>? = languages.flatMap { codes in
                let normalized = Set(codes.map(LanguagePreferences.normalizeLanguageCode))
                return normalized.isEmpty ? nil : normalized
            }

            var existingIDs = Set(items.map(\.id))
            var existingURLs = Set(items.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) })
            var appended: [FeedDirectoryItemDTO] = []
            for item in decoded.items {
                guard !item.isRawURLTitle else { continue }
                if let allowedLangSet,
                   !allowedLangSet.contains(LanguagePreferences.normalizeLanguageCode(item.language)) {
                    continue
                }
                let normURL = AuthorIdentityMatcher.normalizedFeedURL(item.feedURL)
                guard !existingIDs.contains(item.id), !existingURLs.contains(normURL) else { continue }
                existingIDs.insert(item.id)
                existingURLs.insert(normURL)
                appended.append(item)
            }
            if !appended.isEmpty {
                items.append(contentsOf: appended)
                if availableLanguages.isEmpty {
                    availableLanguages = Self.computeLanguageCounts(items: items, rsshubEnabled: rsshubEnabled)
                }
            }
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            Self.logger.debug("Edge podcasts refresh skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Calls `POST /v1/feeds/resolve` for live URL `<link rel="alternate">` discovery, RSSHub Radar
    /// route detection, and server-side keyword/namespace lookup. Returns `nil` cleanly when offline.
    public func resolveFeeds(input: String, langs: [String]?) async -> FeedResolveResponseDTO? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }

        do {
            let body = FeedResolveRequestDTO(input: trimmed, langs: langs)
            let bodyData = try JSONEncoder().encode(body)

            if let customDataLoader {
                let endpoint = LiveServicesManager.v1Endpoint("feeds/resolve") ?? LiveServicesManager.apiBaseURL.appendingPathComponent("feeds/resolve")
                var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.httpBody = bodyData
                let (data, response) = try await customDataLoader(request)
                guard !Task.isCancelled,
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200 else {
                    return nil
                }
                return try JSONDecoder().decode(FeedResolveResponseDTO.self, from: data)
            }

            #if DEBUG && targetEnvironment(simulator)
            if let stubURL = Self.acceptanceStubURL(path: "/v1/feeds/resolve", queryItems: nil) {
                var request = URLRequest(url: stubURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.httpBody = bodyData
                let (data, response) = try await LiveServicesManager.productHTTP.data(for: request)
                guard !Task.isCancelled,
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200 else {
                    return nil
                }
                return try JSONDecoder().decode(FeedResolveResponseDTO.self, from: data)
            }
            #endif

            guard let lease = LiveServicesManager.productReadLease,
                  let endpoint = LiveServicesManager.v1Endpoint("feeds/resolve") else {
                return nil
            }
            var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = bodyData
            let (data, response) = try await LiveServicesManager.dataForProductRead(
                request,
                purpose: .feed,
                expectedLease: lease
            )
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200 else {
                return nil
            }
            return try JSONDecoder().decode(FeedResolveResponseDTO.self, from: data)
        } catch is CancellationError {
            return nil
        } catch let urlError as URLError where urlError.code == .cancelled {
            return nil
        } catch {
            Self.logger.debug("Edge /v1/feeds/resolve fallback: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Local Filtering & Ranking Queries (Strict Content-Language Isolation)

    /// Returns directory feeds strictly filtered by active language selection (`nil` = All Languages)
    /// and category, fairly round-robin interleaved across selected languages when multiple are opted in.
    public func filteredItems(
        languages: [String]?,
        category: FeedDirectoryCategory,
        query: String = "",
        limit: Int? = nil
    ) -> [FeedDirectoryItemDTO] {
        if category == .writers && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return filteredWriters(languages: languages, query: "", limit: limit)
        }

        let normalizedFilterSet: Set<String>? = languages.flatMap { codes in
            let set = Set(codes.map(LanguagePreferences.normalizeLanguageCode))
            return set.isEmpty ? nil : set
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // When searching by keyword, include both `items` and `writers` deduplicated by feed URL.
        let pool: [FeedDirectoryItemDTO]
        if needle.isEmpty {
            pool = items
        } else {
            var seenURLs = Set<String>()
            var combined: [FeedDirectoryItemDTO] = []
            combined.reserveCapacity(items.count + writers.count)
            for item in items {
                let key = AuthorIdentityMatcher.normalizedFeedURL(item.feedURL)
                if seenURLs.insert(key).inserted {
                    combined.append(item)
                }
            }
            for writer in writers {
                let key = AuthorIdentityMatcher.normalizedFeedURL(writer.feedURL)
                if seenURLs.insert(key).inserted {
                    combined.append(writer)
                }
            }
            pool = combined
        }

        let matching = pool.filter { item in
            guard !item.isRawURLTitle, item.isAvailable(rsshubEnabled: rsshubEnabled) else { return false }

            if let langSet = normalizedFilterSet {
                let itemLang = LanguagePreferences.normalizeLanguageCode(item.language)
                if !langSet.contains(itemLang) {
                    return false
                }
            }

            if needle.isEmpty {
                let matchesCat: Bool
                if category == .writers {
                    matchesCat = item.sourceKind.lowercased() == "writer"
                        || item.categories.contains(where: { category.matches(categorySlug: $0) })
                } else if category == .podcasts {
                    matchesCat = item.sourceKind.lowercased() == "podcast"
                        || item.categories.contains(where: { category.matches(categorySlug: $0) })
                } else {
                    matchesCat = item.categories.contains(where: { category.matches(categorySlug: $0) })
                }
                if !matchesCat { return false }
            } else {
                let matchesQuery = item.title.lowercased().contains(needle)
                    || item.subtitle.lowercased().contains(needle)
                    || item.siteDomain.lowercased().contains(needle)
                    || item.feedURL.lowercased().contains(needle)
                    || item.categories.contains(where: { $0.lowercased().contains(needle) })
                if !matchesQuery { return false }
            }

            return true
        }

        let ordered: [FeedDirectoryItemDTO]
        if needle.isEmpty {
            ordered = FeedDirectoryItemDTO.interleavedByLanguage(
                matching,
                preferredLanguages: languages,
                normalizeLanguage: LanguagePreferences.normalizeLanguageCode
            )
        } else {
            ordered = matching.sorted { lhs, rhs in
                let lPrefix = lhs.title.lowercased().hasPrefix(needle)
                let rPrefix = rhs.title.lowercased().hasPrefix(needle)
                if lPrefix != rPrefix { return lPrefix }
                return FeedDirectoryItemDTO.hasHigherAuthority(lhs, rhs)
            }
        }

        if let limit, limit > 0 {
            return Array(ordered.prefix(limit))
        }
        return ordered
    }

    /// Returns dynamic live writers (`response.writers` + any `items` with `source_kind == "writer"`),
    /// strictly isolated to `languages` when non-nil and deduplicated by canonical author ID / feed URL.
    public func filteredWriters(
        languages: [String]?,
        query: String = "",
        limit: Int? = nil
    ) -> [FeedDirectoryItemDTO] {
        let normalizedFilterSet: Set<String>? = languages.flatMap { codes in
            let set = Set(codes.map(LanguagePreferences.normalizeLanguageCode))
            return set.isEmpty ? nil : set
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var seenAuthorIDs = Set<String>()
        var seenFeedKeys = Set<String>()
        var combined: [FeedDirectoryItemDTO] = []

        func appendIfUnique(_ candidate: FeedDirectoryItemDTO) {
            guard !candidate.isRawURLTitle, candidate.isAvailable(rsshubEnabled: rsshubEnabled) else { return }
            if let langSet = normalizedFilterSet {
                let itemLang = LanguagePreferences.normalizeLanguageCode(candidate.language)
                guard langSet.contains(itemLang) else { return }
            }
            if !needle.isEmpty {
                let matches = candidate.title.lowercased().contains(needle)
                    || candidate.subtitle.lowercased().contains(needle)
                    || candidate.siteDomain.lowercased().contains(needle)
                    || candidate.feedURL.lowercased().contains(needle)
                guard matches else { return }
            }
            let authorKey = candidate.canonicalAuthorID.lowercased()
            let feedKey = AuthorIdentityMatcher.normalizedFeedURL(candidate.feedURL)
            guard !seenAuthorIDs.contains(authorKey), !seenFeedKeys.contains(feedKey) else { return }
            seenAuthorIDs.insert(authorKey)
            seenFeedKeys.insert(feedKey)
            combined.append(candidate)
        }

        for writer in writers {
            appendIfUnique(writer)
        }
        for item in items where item.sourceKind.lowercased() == "writer"
            || item.categories.contains(where: { FeedDirectoryCategory.writers.matches(categorySlug: $0) }) {
            appendIfUnique(item)
        }

        let ordered = FeedDirectoryItemDTO.interleavedByLanguage(
            combined,
            preferredLanguages: languages,
            normalizeLanguage: LanguagePreferences.normalizeLanguageCode
        )
        if let limit, limit > 0 {
            return Array(ordered.prefix(limit))
        }
        return ordered
    }

    /// Groups live dynamic writers cleanly into topic-first carousels (zero hardcoded NYT/Atlantic
    /// English lists; strictly honors active language isolation).
    public func groupedWriters(languages: [String]?) -> [DynamicWriterGroup] {
        let allWriters = filteredWriters(languages: languages)
        guard !allWriters.isEmpty else { return [] }

        var groups: [DynamicWriterGroup] = []
        let featured = Array(allWriters.prefix(12))
        groups.append(
            DynamicWriterGroup(
                id: "featured-writers",
                title: String(localized: "Featured Writers"),
                writers: featured
            )
        )

        let topicCategories: [FeedDirectoryCategory] = [
            .aiTech, .engineering, .science, .finance, .design, .news, .culture
        ]
        for category in topicCategories {
            let matching = allWriters.filter { writer in
                writer.categories.contains(where: { category.matches(categorySlug: $0) })
            }
            if matching.count >= 2 && matching.count < allWriters.count {
                groups.append(
                    DynamicWriterGroup(
                        id: "writers-\(category.rawValue)",
                        title: category.title,
                        writers: matching
                    )
                )
            }
        }
        return groups
    }

    /// Result returned by `popularResult(languages:limit:)`.
    /// Strict content-language isolation (#144): NEVER backfills foreign-language items when specific
    /// language(s) are selected (`isGlobalFallback` is always `false`).
    public struct PopularFeedResult: Sendable {
        public let items: [FeedDirectoryItemDTO]
        public let isGlobalFallback: Bool

        public init(items: [FeedDirectoryItemDTO], isGlobalFallback: Bool = false) {
            self.items = items
            self.isGlobalFallback = isGlobalFallback
        }
    }

    /// Returns Popular feeds strictly matching `languages` and real live `"popular"` authority
    /// (never leaking foreign-language feeds, never backfilling `"popular"` from unranked items,
    /// and hiding Popular unless at least `minimumAuthoritativePopularCount` authoritative items exist).
    public func popularResult(languages: [String]?, limit: Int = 6) -> PopularFeedResult {
        let allPopular = filteredItems(languages: languages, category: .popular, query: "", limit: nil)
        guard allPopular.count >= Self.minimumAuthoritativePopularCount else {
            return PopularFeedResult(items: [], isGlobalFallback: false)
        }
        let capped = limit > 0 ? Array(allPopular.prefix(limit)) : allPopular
        return PopularFeedResult(items: capped, isGlobalFallback: false)
    }

    /// Returns ONLY categories that have genuine available content for `languages` (strict 宁缺毋滥):
    /// `.popular` requires `>= minimumAuthoritativePopularCount` authoritative items; all other
    /// categories require at least 1 available item/writer.
    public func visibleCategories(languages: [String]?) -> [FeedDirectoryCategory] {
        FeedDirectoryCategory.allCases.filter { category in
            switch category {
            case .popular:
                return !popularItems(languages: languages, limit: Self.minimumAuthoritativePopularCount).isEmpty
            case .writers:
                return !filteredWriters(languages: languages, limit: 1).isEmpty
            default:
                return !filteredItems(languages: languages, category: category, query: "", limit: 1).isEmpty
            }
        }
    }

    /// Convenience helper for Popular feeds strictly matching `languages`.
    public func popularItems(languages: [String]?, limit: Int = 6) -> [FeedDirectoryItemDTO] {
        popularResult(languages: languages, limit: limit).items
    }

    /// Backward-compatible alias for `popularItems(languages:limit:)`.
    public func trendingItems(languages: [String]?, limit: Int = 6) -> [FeedDirectoryItemDTO] {
        popularItems(languages: languages, limit: limit)
    }

    /// Returns the number of live directory feeds available for a given BCP-47 language code.
    public func feedCount(forLanguageCode code: String) -> Int {
        let normalized = LanguagePreferences.normalizeLanguageCode(code)
        if let entry = availableLanguages.first(where: { LanguagePreferences.normalizeLanguageCode($0.code) == normalized }) {
            return entry.count
        }
        return items.filter {
            $0.isAvailable(rsshubEnabled: rsshubEnabled)
                && LanguagePreferences.normalizeLanguageCode($0.language) == normalized
        }.count
    }

    /// Returns dynamic topic Starter Packs strictly isolated to `languages` (zero foreign-language
    /// leakage for single-language users, keeping only sources subscribable under `rsshubEnabled`).
    public func visibleStarterPacks(languages: [String]?) -> [FeedStarterPackDTO] {
        let allowedLangSet: Set<String>? = languages.flatMap { codes in
            let normalized = Set(codes.map(LanguagePreferences.normalizeLanguageCode))
            return normalized.isEmpty ? nil : normalized
        }

        let usablePacks: [FeedStarterPackDTO] = starterPacks.compactMap { pack in
            let allAvailable = pack.availableItems(rsshubEnabled: rsshubEnabled)
            let usable = pack.availableItems(
                rsshubEnabled: rsshubEnabled,
                allowedLanguages: allowedLangSet,
                normalizeLanguage: LanguagePreferences.normalizeLanguageCode
            )
            guard !usable.isEmpty else { return nil }
            // If filtering down a multi-language cached pack to specific languages, mirror Edge's
            // minimum >= 3 item quality floor so sparse 1-item packs are omitted rather than leaked.
            if allowedLangSet != nil && usable.count < allAvailable.count && usable.count < 3 {
                return nil
            }
            let effectiveLanguages = Array(
                Set(usable.map { LanguagePreferences.normalizeLanguageCode($0.language) })
            ).sorted()
            return FeedStarterPackDTO(
                id: pack.id,
                slug: pack.slug,
                title: pack.title,
                subtitle: pack.subtitle,
                icon: pack.icon,
                accentToken: pack.accentToken,
                languages: effectiveLanguages.isEmpty ? pack.languages : effectiveLanguages,
                itemIDs: usable.map(\.id),
                items: usable,
                generatedAt: pack.generatedAt
            )
        }
        return FeedStarterPackDTO.orderedForLanguages(
            usablePacks,
            preferredLanguages: languages,
            normalizeLanguage: LanguagePreferences.normalizeLanguageCode
        )
    }

    /// Returns generic protocol route builders available under current Edge capabilities and language preference.
    public func visibleRouteBuilders(languages: [String]?) -> [PlatformRouteBuilderDTO] {
        let filtered = routeBuilders.filter { builder in
            if builder.isRssHubTemplate && !rsshubEnabled {
                return false
            }
            return true
        }
        guard let languages, !languages.isEmpty else { return filtered }
        let langSet = Set(languages.map(LanguagePreferences.normalizeLanguageCode))
        return filtered.sorted { lhs, rhs in
            let lMatches = lhs.languages.contains { langSet.contains(LanguagePreferences.normalizeLanguageCode($0)) }
            let rMatches = rhs.languages.contains { langSet.contains(LanguagePreferences.normalizeLanguageCode($0)) }
            if lMatches != rMatches { return lMatches }
            return false
        }
    }

    // MARK: - Network Fetch Plumbing

    private func fetchDirectoryPayload(
        langsKey: String,
        category: String,
        limit: Int,
        timeoutInterval: TimeInterval = 12
    ) async throws -> Data {
        let queryItems = [
            URLQueryItem(name: "langs", value: langsKey),
            URLQueryItem(name: "category", value: category),
            URLQueryItem(name: "limit", value: String(limit))
        ]

        if let customDataLoader {
            let base = LiveServicesManager.v1Endpoint("feeds/directory")
                ?? LiveServicesManager.apiBaseURL.appendingPathComponent("feeds/directory")
            guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
                throw URLError(.badURL)
            }
            comps.queryItems = queryItems
            guard let url = comps.url else { throw URLError(.badURL) }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutInterval)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await customDataLoader(request)
            guard let http = response as? HTTPURLResponse else {
                throw ResilientHTTPClientError.invalidHTTPResponse
            }
            guard http.statusCode == 200 else {
                let body = String(data: data.prefix(2048), encoding: .utf8) ?? ""
                throw ResilientHTTPClientError.httpStatus(statusCode: http.statusCode, body: body)
            }
            return data
        }

        #if DEBUG && targetEnvironment(simulator)
        if Self.isAcceptanceOfflineStubForced() {
            throw URLError(.notConnectedToInternet)
        }
        if let stubURL = Self.acceptanceStubURL(path: "/v1/feeds/directory", queryItems: queryItems) {
            var request = URLRequest(url: stubURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await LiveServicesManager.productHTTP.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw ResilientHTTPClientError.invalidHTTPResponse
            }
            guard http.statusCode == 200 else {
                let body = String(data: data.prefix(2048), encoding: .utf8) ?? ""
                throw ResilientHTTPClientError.httpStatus(statusCode: http.statusCode, body: body)
            }
            return data
        }
        #endif

        guard let lease = LiveServicesManager.productReadLease else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let endpoint = LiveServicesManager.v1Endpoint("feeds/directory"),
              var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        comps.queryItems = queryItems
        guard let url = comps.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutInterval)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await LiveServicesManager.dataForProductRead(
            request,
            purpose: .feed,
            expectedLease: lease
        )
        guard let http = response as? HTTPURLResponse else {
            throw ResilientHTTPClientError.invalidHTTPResponse
        }
        guard http.statusCode == 200 else {
            let body = String(data: data.prefix(2048), encoding: .utf8) ?? ""
            throw ResilientHTTPClientError.httpStatus(statusCode: http.statusCode, body: body)
        }
        return data
    }

    #if DEBUG && targetEnvironment(simulator)
    private static func isAcceptanceOfflineStubForced() -> Bool {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("--acceptance-screen") else { return false }
        return process.environment["READERPOD_TEST_DIRECTORY_OFFLINE"] == "1"
    }

    private static func acceptanceStubURL(path: String, queryItems: [URLQueryItem]?) -> URL? {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("--acceptance-screen"),
              let rawPort = process.environment["READERPOD_TEST_DIRECTORY_PORT"],
              let port = Int(rawPort),
              (1024...65535).contains(port) else {
            return nil
        }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = port
        comps.path = path
        comps.queryItems = queryItems
        return comps.url
    }
    #endif

    // MARK: - Snapshot Hydration & Bounded Application Support Disk Cache

    private func applySnapshot(
        _ response: FeedDirectoryResponseDTO,
        fromEdge: Bool,
        refreshedAt: Date?
    ) {
        let cleanItems = Self.sanitizeDirectoryItems(response.items)
        let cleanWriters = Self.sanitizeDirectoryItems(response.writers)
        self.items = cleanItems
        self.writers = cleanWriters
        if !response.routeBuilders.isEmpty {
            self.routeBuilders = response.routeBuilders
        }
        self.rsshubEnabled = response.capabilities.rsshubEnabled
        self.generatedAt = response.generatedAt
        self.starterPacks = Self.resolveStarterPacks(
            from: response.starterPacks,
            items: cleanItems
        )
        if !response.availableLanguages.isEmpty {
            self.availableLanguages = response.availableLanguages
        } else {
            self.availableLanguages = Self.computeLanguageCounts(
                items: cleanItems,
                rsshubEnabled: response.capabilities.rsshubEnabled
            )
        }
        if let refreshedAt {
            self.lastRefreshedAt = refreshedAt
        }
        if fromEdge {
            self.isLoadedFromEdge = true
        }
    }

    internal nonisolated static func sanitizeDirectoryItems(
        _ incoming: [FeedDirectoryItemDTO]
    ) -> [FeedDirectoryItemDTO] {
        incoming.filter { !$0.isRawURLTitle }
    }

    private func applyMatchingCachedSnapshot(
        from envelope: FeedDirectoryLastRefreshCache,
        languages: [String]?,
        langsKey: String
    ) {
        // 1. Exact cached match for the requested `langsKey`
        if let exact = envelope.entries.first(where: { $0.langsKey == langsKey }) {
            hasLoadedDiskCache = true
            applySnapshot(exact.response, fromEdge: false, refreshedAt: exact.cachedAt)
            return
        }

        // 2. Superset cached snapshot (e.g. `"all"` or `"zh-Hans,en"` when user narrows to `"zh-Hans"`),
        // strictly filtered to `languages` so zero foreign-language items can ever leak.
        guard let languages, !languages.isEmpty else {
            if let latest = envelope.entries.first {
                hasLoadedDiskCache = true
                applySnapshot(latest.response, fromEdge: false, refreshedAt: latest.cachedAt)
            }
            return
        }

        let allowedSet = Set(languages.map(LanguagePreferences.normalizeLanguageCode))
        for entry in envelope.entries {
            let matchingItems = entry.response.items.filter {
                allowedSet.contains(LanguagePreferences.normalizeLanguageCode($0.language))
            }
            let matchingWriters = entry.response.writers.filter {
                allowedSet.contains(LanguagePreferences.normalizeLanguageCode($0.language))
            }
            let matchingPacks: [FeedStarterPackDTO] = entry.response.starterPacks.compactMap { pack in
                let filteredPackItems = pack.items.filter {
                    allowedSet.contains(LanguagePreferences.normalizeLanguageCode($0.language))
                }
                guard !filteredPackItems.isEmpty else { return nil }
                if filteredPackItems.count < pack.items.count && filteredPackItems.count < 3 {
                    return nil
                }
                return FeedStarterPackDTO(
                    id: pack.id,
                    slug: pack.slug,
                    title: pack.title,
                    subtitle: pack.subtitle,
                    icon: pack.icon,
                    accentToken: pack.accentToken,
                    languages: Array(allowedSet).sorted(),
                    itemIDs: filteredPackItems.map(\.id),
                    items: filteredPackItems,
                    generatedAt: pack.generatedAt
                )
            }
            if !matchingItems.isEmpty || !matchingWriters.isEmpty || !matchingPacks.isEmpty {
                let filteredResponse = FeedDirectoryResponseDTO(
                    contractVersion: entry.response.contractVersion,
                    capabilities: entry.response.capabilities,
                    availableLanguages: entry.response.availableLanguages,
                    availableCategories: entry.response.availableCategories,
                    items: matchingItems,
                    writers: matchingWriters,
                    routeBuilders: entry.response.routeBuilders,
                    starterPacks: matchingPacks,
                    generatedAt: entry.response.generatedAt
                )
                hasLoadedDiskCache = true
                applySnapshot(filteredResponse, fromEdge: false, refreshedAt: entry.cachedAt)
                return
            }
        }
    }

    internal nonisolated static func resolveStarterPacks(
        from incoming: [FeedStarterPackDTO],
        items: [FeedDirectoryItemDTO]
    ) -> [FeedStarterPackDTO] {
        var itemsByID: [String: FeedDirectoryItemDTO] = [:]
        itemsByID.reserveCapacity(items.count)
        for item in items where itemsByID[item.id] == nil {
            itemsByID[item.id] = item
        }
        return incoming.compactMap { pack in
            let hydrated = pack.hydrated(using: itemsByID)
            return hydrated.items.isEmpty ? nil : hydrated
        }
    }

    private nonisolated static func mergingSnapshot(
        _ response: FeedDirectoryResponseDTO,
        langsKey: String,
        cachedAt: Date,
        into existing: FeedDirectoryLastRefreshCache?
    ) -> FeedDirectoryLastRefreshCache {
        var nextEntries = (existing?.entries ?? []).filter { $0.langsKey != langsKey }
        nextEntries.insert(
            FeedDirectoryLastRefreshCache.Entry(
                langsKey: langsKey,
                cachedAt: cachedAt,
                response: response
            ),
            at: 0
        )
        if nextEntries.count > FeedDirectoryLastRefreshCache.maxSnapshots {
            nextEntries = Array(nextEntries.prefix(FeedDirectoryLastRefreshCache.maxSnapshots))
        }
        return FeedDirectoryLastRefreshCache(
            schemaVersion: FeedDirectoryLastRefreshCache.currentSchemaVersion,
            lastLangsKey: langsKey,
            entries: nextEntries
        )
    }

    private nonisolated static func computeLanguageCounts(
        items: [FeedDirectoryItemDTO],
        rsshubEnabled: Bool
    ) -> [FeedDirectoryLanguageCountDTO] {
        var counts: [String: Int] = [:]
        for item in items where item.isAvailable(rsshubEnabled: rsshubEnabled) {
            let code = LanguagePreferences.normalizeLanguageCode(item.language)
            counts[code, default: 0] += 1
        }
        return counts
            .map { FeedDirectoryLanguageCountDTO(code: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.code < rhs.code
            }
    }

    private func resolvedCacheFileURL() -> URL {
        if let customCacheFileURL {
            return customCacheFileURL
        }
        #if DEBUG && targetEnvironment(simulator)
        let process = ProcessInfo.processInfo
        if process.arguments.contains("--acceptance-screen"),
           let isolation = process.environment["READERPOD_TEST_DIRECTORY_CACHE_ISOLATION"],
           !isolation.isEmpty {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("readerpod-dir-test-\(isolation)", isDirectory: true)
                .appendingPathComponent(Self.cacheFileName)
        }
        #endif
        return Self.defaultApplicationSupportCacheURL()
    }

    internal nonisolated static func defaultApplicationSupportCacheURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent(cacheFileName)
    }

    private nonisolated static func removeLegacyCachesFileIfPresent() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return
        }
        let legacyURL = caches
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent(legacyCacheFileName)
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            try? FileManager.default.removeItem(at: legacyURL)
        }
    }

    private nonisolated static func writeDiskCache(
        _ envelope: FeedDirectoryLastRefreshCache,
        to fileURL: URL
    ) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var candidate = envelope
        while !candidate.entries.isEmpty {
            guard let data = try? encoder.encode(candidate) else { return }
            if data.count <= FeedDirectoryLastRefreshCache.maxCacheBytes {
                do {
                    try FileManager.default.createDirectory(
                        at: fileURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try data.write(to: fileURL, options: .atomic)
                } catch {
                    logger.warning("Failed to persist feed directory last-refresh cache: \(error.localizedDescription, privacy: .public)")
                }
                return
            }
            if candidate.entries.count == 1 {
                logger.warning("Skipping feed directory disk cache write (single snapshot exceeds 2 MiB cap)")
                return
            }
            candidate = FeedDirectoryLastRefreshCache(
                schemaVersion: candidate.schemaVersion,
                lastLangsKey: candidate.lastLangsKey,
                entries: Array(candidate.entries.dropLast())
            )
        }
    }

    private nonisolated static func loadBundledConfig() -> FeedDirectoryConfigDTO? {
        guard let configURL = Bundle.main.url(forResource: "feed-directory-config", withExtension: "json")
            ?? Bundle.main.url(forResource: "feed-directory-config", withExtension: "json", subdirectory: "Resources"),
              let data = try? Data(contentsOf: configURL) else {
            return nil
        }
        return try? JSONDecoder().decode(FeedDirectoryConfigDTO.self, from: data)
    }

    private struct LocalDiskAndConfigLoad: Sendable {
        let cache: FeedDirectoryLastRefreshCache?
        let config: FeedDirectoryConfigDTO?
    }

    /// Loads last-refresh disk cache from Application Support (if valid) and pure-structural
    /// `route_builders` config strictly off MainActor (AGENTS.md Rule 60).
    private nonisolated static func loadDiskCacheAndConfig(
        cacheFileURL: URL,
        configLoader: @escaping @Sendable () -> FeedDirectoryConfigDTO?
    ) async -> LocalDiskAndConfigLoad {
        // detached-justification: decode Application Support disk cache and structural route_builders off MainActor to keep Frame-0 smooth.
        await Task.detached(priority: .userInitiated) {
            let config = configLoader()
            var loadedCache: FeedDirectoryLastRefreshCache? = nil
            if let data = try? Data(contentsOf: cacheFileURL),
               data.count <= FeedDirectoryLastRefreshCache.maxCacheBytes {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let decoded = try? decoder.decode(FeedDirectoryLastRefreshCache.self, from: data),
                   decoded.schemaVersion == FeedDirectoryLastRefreshCache.currentSchemaVersion,
                   !decoded.entries.isEmpty {
                    loadedCache = decoded
                }
            }
            return LocalDiskAndConfigLoad(cache: loadedCache, config: config)
        }.value
    }
}

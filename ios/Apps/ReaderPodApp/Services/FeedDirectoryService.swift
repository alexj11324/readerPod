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

// MARK: - FeedDirectoryService (Edge-First + Disk Cache + Bundled Offline Fallback)

/// Loads ReaderPod's curated multi-language RSS & RSSHub directory from Cloudflare Edge
/// (`GET /v1/feeds/directory`) and performs live URL/keyword auto-discovery (`POST /v1/feeds/resolve`)
/// strictly via `LiveServicesManager.dataForProductRead` (AGENTS.md D6 — zero bare `URLSession.shared`).
///
/// Offline & pre-deploy resilience:
/// - Persists the latest Edge directory JSON inside the Caches directory (never `UserDefaults` — D3).
/// - Seamlessly falls back to the bundled `feed-directory-v1.json` when offline or if Edge hasn't
///   deployed `/v1/feeds/directory` yet, advertising `rsshubEnabled = false` so entries with
///   `fallbackFeedURL` (e.g. 少数派) remain immediately subscribable and auto-upgrade to `rsshub://`
///   once Edge advertises `capabilities.rsshub_enabled == true`.
@Observable
@MainActor
public final class FeedDirectoryService {
    public static let shared = FeedDirectoryService()

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "FeedDirectoryService")
    private nonisolated static let cacheFileName = "feed-directory-cache-v1.json"
    private static let cacheTTL: TimeInterval = 15 * 60

    public private(set) var items: [FeedDirectoryItemDTO] = []
    public private(set) var routeBuilders: [PlatformRouteBuilderDTO] = []
    public private(set) var starterPacks: [FeedStarterPackDTO] = []
    public private(set) var availableLanguages: [FeedDirectoryLanguageCountDTO] = []
    public private(set) var rsshubEnabled: Bool = false
    public private(set) var isLoadingDirectory: Bool = false
    public private(set) var isLoadedFromEdge: Bool = false

    private var bundledFallbackStarterPacks: [FeedStarterPackDTO] = []
    private var lastEdgeFetchAt: Date? = nil
    private var lastPodcastFetchKey: String? = nil
    private var lastPodcastFetchAt: Date? = nil
    private var didLoadInitialFallback: Bool = false

    private init() {}

    /// Ensures the directory has data (loading disk cache or bundled `feed-directory-v1.json` off-MainActor)
    /// and refreshes from Edge `GET /v1/feeds/directory` when stale or forced.
    public func loadDirectoryIfNeeded(forceRefresh: Bool = false) async {
        if !didLoadInitialFallback {
            didLoadInitialFallback = true
            let localLoad = await Self.loadDiskOrBundledSnapshot()
            if !localLoad.bundledStarterPacks.isEmpty {
                bundledFallbackStarterPacks = localLoad.bundledStarterPacks
            }
            if let localSnapshot = localLoad.snapshot {
                applySnapshot(localSnapshot, fromEdge: false)
            }
        }

        if !forceRefresh,
           isLoadedFromEdge,
           let lastFetch = lastEdgeFetchAt,
           Date().timeIntervalSince(lastFetch) < Self.cacheTTL {
            return
        }

        guard !isLoadingDirectory else { return }
        isLoadingDirectory = true
        defer { isLoadingDirectory = false }

        guard let lease = LiveServicesManager.productReadLease else {
            return
        }

        guard let endpoint = LiveServicesManager.v1Endpoint("feeds/directory"),
              var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return }
        comps.queryItems = [
            URLQueryItem(name: "langs", value: "all"),
            URLQueryItem(name: "category", value: "all"),
            URLQueryItem(name: "limit", value: "200")
        ]
        guard let url = comps.url else { return }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(
                request,
                purpose: .feed,
                expectedLease: lease
            )
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200 else {
                return
            }
            let decoded = try JSONDecoder().decode(FeedDirectoryResponseDTO.self, from: data)
            guard !decoded.items.isEmpty else { return }
            applySnapshot(decoded, fromEdge: true)
            lastEdgeFetchAt = Date()
            // detached-justification: offload bounded JSON cache write strictly off MainActor.
            Task.detached(priority: .utility) {
                Self.writeDiskCache(data)
            }
        } catch is CancellationError {
            return
        } catch {
            Self.logger.debug("Edge /v1/feeds/directory unavailable; using local directory fallback: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Optionally fetches live podcast recommendations (e.g. Apple Podcasts Top Charts via Edge
    /// `GET /v1/feeds/directory?category=podcasts`) and merges them into the local catalog.
    /// Fails silently so bundled podcasts always remain available offline.
    public func loadPodcastsIfNeeded(languages: [String]?) async {
        let langParam: String
        if let languages, !languages.isEmpty {
            langParam = languages.map(LanguagePreferences.normalizeLanguageCode).joined(separator: ",")
        } else {
            langParam = "all"
        }
        if lastPodcastFetchKey == langParam,
           let lastFetch = lastPodcastFetchAt,
           Date().timeIntervalSince(lastFetch) < Self.cacheTTL {
            return
        }
        guard let lease = LiveServicesManager.productReadLease else { return }

        guard let endpoint = LiveServicesManager.v1Endpoint("feeds/directory"),
              var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return }
        comps.queryItems = [
            URLQueryItem(name: "langs", value: langParam),
            URLQueryItem(name: "category", value: FeedDirectoryCategory.podcasts.rawValue),
            URLQueryItem(name: "limit", value: "30")
        ]
        guard let url = comps.url else { return }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(
                request,
                purpose: .feed,
                expectedLease: lease
            )
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200 else {
                return
            }
            let decoded = try JSONDecoder().decode(FeedDirectoryResponseDTO.self, from: data)
            lastPodcastFetchKey = langParam
            lastPodcastFetchAt = Date()
            guard !decoded.items.isEmpty else { return }

            var existingIDs = Set(items.map(\.id))
            var existingURLs = Set(items.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) })
            var appended: [FeedDirectoryItemDTO] = []
            for item in decoded.items {
                let normURL = AuthorIdentityMatcher.normalizedFeedURL(item.feedURL)
                guard !existingIDs.contains(item.id), !existingURLs.contains(normURL) else { continue }
                existingIDs.insert(item.id)
                existingURLs.insert(normURL)
                appended.append(item)
            }
            if !appended.isEmpty {
                items.append(contentsOf: appended)
                availableLanguages = Self.computeLanguageCounts(items: items, rsshubEnabled: rsshubEnabled)
            }
        } catch is CancellationError {
            return
        } catch {
            Self.logger.debug("Edge podcasts refresh skipped; using bundled podcasts: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Calls `POST /v1/feeds/resolve` for live URL `<link rel="alternate">` discovery, RSSHub Radar
    /// route detection, and server-side keyword/namespace lookup. Returns `nil` cleanly when offline
    /// or when Edge hasn't deployed `/v1/feeds/resolve` yet so the UI smoothly uses local filtering.
    public func resolveFeeds(input: String, langs: [String]?) async -> FeedResolveResponseDTO? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              let lease = LiveServicesManager.productReadLease else {
            return nil
        }

        guard let endpoint = LiveServicesManager.v1Endpoint("feeds/resolve") else { return nil }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let body = FeedResolveRequestDTO(input: trimmed, langs: langs)
            request.httpBody = try JSONEncoder().encode(body)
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
        } catch {
            Self.logger.debug("Edge /v1/feeds/resolve fallback: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Local Filtering & Ranking Queries

    /// Returns directory feeds filtered by active language selection (`nil` = all languages)
    /// and category, fairly round-robin interleaved across selected languages when browsing.
    public func filteredItems(
        languages: [String]?,
        category: FeedDirectoryCategory,
        query: String = "",
        limit: Int? = nil
    ) -> [FeedDirectoryItemDTO] {
        let normalizedFilterSet: Set<String>? = languages.map { codes in
            Set(codes.map(LanguagePreferences.normalizeLanguageCode))
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let matching = items.filter { item in
            guard item.isAvailable(rsshubEnabled: rsshubEnabled) else { return false }

            if let langSet = normalizedFilterSet, !langSet.isEmpty {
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
                let lRank = lhs.featuredRank ?? 999
                let rRank = rhs.featuredRank ?? 999
                if lRank != rRank { return lRank < rRank }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }

        if let limit, limit > 0 {
            return Array(ordered.prefix(limit))
        }
        return ordered
    }

    /// Result returned by `popularResult(languages:limit:)` so callers never mislabel
    /// global fallback feeds beneath an unrelated language code.
    public struct PopularFeedResult: Sendable {
        public let items: [FeedDirectoryItemDTO]
        public let isGlobalFallback: Bool

        public init(items: [FeedDirectoryItemDTO], isGlobalFallback: Bool) {
            self.items = items
            self.isGlobalFallback = isGlobalFallback
        }
    }

    /// Returns Popular feeds matching `languages`, or global Popular feeds flagged with
    /// `isGlobalFallback == true` when the selected languages currently have zero curated feeds.
    public func popularResult(languages: [String]?, limit: Int = 6) -> PopularFeedResult {
        let primary = filteredItems(languages: languages, category: .popular, limit: limit)
        if !primary.isEmpty {
            return PopularFeedResult(items: primary, isGlobalFallback: false)
        }
        if let languages, !languages.isEmpty {
            let langSet = Set(languages.map(LanguagePreferences.normalizeLanguageCode))
            let anyInLang = items.filter {
                $0.isAvailable(rsshubEnabled: rsshubEnabled)
                    && langSet.contains(LanguagePreferences.normalizeLanguageCode($0.language))
            }
            if !anyInLang.isEmpty {
                let interleaved = FeedDirectoryItemDTO.interleavedByLanguage(
                    anyInLang,
                    preferredLanguages: languages,
                    normalizeLanguage: LanguagePreferences.normalizeLanguageCode
                )
                return PopularFeedResult(
                    items: Array(interleaved.prefix(limit)),
                    isGlobalFallback: false
                )
            }
            let global = filteredItems(languages: nil, category: .popular, limit: limit)
            return PopularFeedResult(items: global, isGlobalFallback: !global.isEmpty)
        }
        return PopularFeedResult(items: [], isGlobalFallback: false)
    }

    /// Convenience helper for Popular feeds matching `languages` (never silently returns
    /// unrelated global feeds under a language filter; use `popularResult(languages:limit:)`
    /// to render explicit Global Picks disclosure UI).
    public func popularItems(languages: [String]?, limit: Int = 6) -> [FeedDirectoryItemDTO] {
        let result = popularResult(languages: languages, limit: limit)
        return result.isGlobalFallback ? [] : result.items
    }

    /// Backward-compatible alias for `popularItems(languages:limit:)`.
    public func trendingItems(languages: [String]?, limit: Int = 6) -> [FeedDirectoryItemDTO] {
        popularItems(languages: languages, limit: limit)
    }

    /// Returns the number of curated feeds available for a given BCP-47 language code.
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

    /// Returns curated Starter Packs ordered so packs matching active discovery languages appear first,
    /// keeping only sources currently available under Edge's `rsshubEnabled` capability.
    public func visibleStarterPacks(languages: [String]?) -> [FeedStarterPackDTO] {
        let usablePacks: [FeedStarterPackDTO] = starterPacks.compactMap { pack in
            let usable = pack.availableItems(rsshubEnabled: rsshubEnabled)
            guard !usable.isEmpty else { return nil }
            return FeedStarterPackDTO(
                id: pack.id,
                slug: pack.slug,
                title: pack.title,
                subtitle: pack.subtitle,
                icon: pack.icon,
                accentToken: pack.accentToken,
                languages: pack.languages,
                itemIDs: usable.map(\.id),
                items: usable
            )
        }
        return FeedStarterPackDTO.orderedForLanguages(
            usablePacks,
            preferredLanguages: languages,
            normalizeLanguage: LanguagePreferences.normalizeLanguageCode
        )
    }

    /// Returns route builders available under current Edge capabilities and language preference.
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

    // MARK: - Snapshot & Disk Cache Plumbing

    private func applySnapshot(_ response: FeedDirectoryResponseDTO, fromEdge: Bool) {
        self.items = response.items
        self.routeBuilders = response.routeBuilders
        self.rsshubEnabled = response.capabilities.rsshubEnabled
        self.starterPacks = Self.resolveStarterPacks(
            from: response.starterPacks,
            fallbackPacks: bundledFallbackStarterPacks,
            items: response.items
        )
        if !response.availableLanguages.isEmpty {
            self.availableLanguages = response.availableLanguages
        } else {
            self.availableLanguages = Self.computeLanguageCounts(
                items: response.items,
                rsshubEnabled: response.capabilities.rsshubEnabled
            )
        }
        if fromEdge {
            self.isLoadedFromEdge = true
        }
    }

    internal nonisolated static func resolveStarterPacks(
        from incoming: [FeedStarterPackDTO],
        fallbackPacks: [FeedStarterPackDTO],
        items: [FeedDirectoryItemDTO]
    ) -> [FeedStarterPackDTO] {
        var itemsByID: [String: FeedDirectoryItemDTO] = [:]
        itemsByID.reserveCapacity(items.count)
        for item in items where itemsByID[item.id] == nil {
            itemsByID[item.id] = item
        }
        let source = incoming.isEmpty ? fallbackPacks : incoming
        return source.compactMap { pack in
            let hydrated = pack.hydrated(using: itemsByID)
            return hydrated.items.isEmpty ? nil : hydrated
        }
    }

    private struct LocalSnapshotLoad: Sendable {
        let snapshot: FeedDirectoryResponseDTO?
        let bundledStarterPacks: [FeedStarterPackDTO]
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

    private nonisolated static func cacheFileURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent(cacheFileName)
    }

    private nonisolated static func writeDiskCache(_ data: Data) {
        let fileURL = cacheFileURL()
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Loads cached Edge response from disk (if valid) or falls back to the bundled `feed-directory-v1.json`.
    /// Runs off MainActor so SwiftUI views never block on disk I/O (AGENTS.md Rule 60).
    private nonisolated static func loadDiskOrBundledSnapshot() async -> LocalSnapshotLoad {
        // detached-justification: decode cached or bundled JSON off MainActor to keep Frame-0 smooth.
        await Task.detached(priority: .userInitiated) {
            let bundledBundle: FeedDirectoryBundleDTO? = {
                guard let bundledURL = Bundle.main.url(forResource: "feed-directory-v1", withExtension: "json")
                    ?? Bundle.main.url(forResource: "feed-directory-v1", withExtension: "json", subdirectory: "Resources"),
                      let data = try? Data(contentsOf: bundledURL) else {
                    return nil
                }
                return try? JSONDecoder().decode(FeedDirectoryBundleDTO.self, from: data)
            }()
            let bundledHydratedPacks = bundledBundle?.hydratedStarterPacks() ?? []

            let diskURL = cacheFileURL()
            if let data = try? Data(contentsOf: diskURL),
               let cached = try? JSONDecoder().decode(FeedDirectoryResponseDTO.self, from: data),
               !cached.items.isEmpty {
                let resolvedPacks = resolveStarterPacks(
                    from: cached.starterPacks,
                    fallbackPacks: bundledHydratedPacks,
                    items: cached.items
                )
                let mergedCached = FeedDirectoryResponseDTO(
                    contractVersion: cached.contractVersion,
                    capabilities: cached.capabilities,
                    availableLanguages: cached.availableLanguages,
                    availableCategories: cached.availableCategories,
                    items: cached.items,
                    routeBuilders: cached.routeBuilders,
                    starterPacks: resolvedPacks
                )
                return LocalSnapshotLoad(snapshot: mergedCached, bundledStarterPacks: bundledHydratedPacks)
            }

            guard let bundle = bundledBundle else {
                return LocalSnapshotLoad(snapshot: nil, bundledStarterPacks: [])
            }
            let counts = computeLanguageCounts(items: bundle.items, rsshubEnabled: false)
            let snapshot = FeedDirectoryResponseDTO(
                contractVersion: bundle.contractVersion,
                capabilities: FeedDirectoryCapabilitiesDTO(rsshubEnabled: false),
                availableLanguages: counts,
                availableCategories: FeedDirectoryCategory.allCases.map(\.rawValue),
                items: bundle.items,
                routeBuilders: bundle.routeBuilders,
                starterPacks: bundledHydratedPacks
            )
            return LocalSnapshotLoad(snapshot: snapshot, bundledStarterPacks: bundledHydratedPacks)
        }.value
    }
}

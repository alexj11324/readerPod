import Foundation
import OSLog
import ReaderPodCore

// MARK: - Author Entity Profile

public struct AuthorResolvedArticle: Sendable, Equatable, Codable {
    public let title: String
    public let url: String
    public let publishedAt: String?
    public let summary: String?
    public let sourceName: String?
    public let coverImageURL: String?

    enum CodingKeys: String, CodingKey {
        case title
        case url
        case publishedAt = "published_at"
        case summary
        case sourceName = "source_name"
        case coverImageURL = "cover_image_url"
    }

    public init(
        title: String,
        url: String,
        publishedAt: String? = nil,
        summary: String? = nil,
        sourceName: String? = nil,
        coverImageURL: String? = nil
    ) {
        self.title = title
        self.url = url
        self.publishedAt = publishedAt
        self.summary = summary
        self.sourceName = sourceName
        self.coverImageURL = coverImageURL
    }
}

public struct AuthorEntityProfile: Sendable, Equatable, Codable {
    public let domain: String
    public let displayName: String
    public let isPersonalSite: Bool
    public let avatarURL: String?
    public let feedURL: String?
    public let articles: [AuthorResolvedArticle]

    public init(
        domain: String,
        displayName: String,
        isPersonalSite: Bool,
        avatarURL: String? = nil,
        feedURL: String? = nil,
        articles: [AuthorResolvedArticle] = []
    ) {
        self.domain = domain
        self.displayName = displayName
        self.isPersonalSite = isPersonalSite
        self.avatarURL = avatarURL
        self.feedURL = feedURL
        self.articles = articles
    }

    enum CodingKeys: String, CodingKey {
        case domain
        case displayName
        case isPersonalSite
        case avatarURL
        case feedURL
        case articles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        domain = try container.decode(String.self, forKey: .domain)
        displayName = try container.decode(String.self, forKey: .displayName)
        isPersonalSite = try container.decode(Bool.self, forKey: .isPersonalSite)
        avatarURL = try container.decodeIfPresent(String.self, forKey: .avatarURL)
        feedURL = try container.decodeIfPresent(String.self, forKey: .feedURL)
        articles = try container.decodeIfPresent([AuthorResolvedArticle].self, forKey: .articles) ?? []
    }
}

// MARK: - Author Directory

@MainActor
public enum AuthorDirectory {
    private static let legacyCacheDefaultsKey = "readerpod.authorDirectory.cache.v2"
    private static let cacheTTLSeconds: TimeInterval = 24 * 60 * 60
    private static let maxCachedEntries = 200
    private nonisolated static let logger = Logger(subsystem: "app.readerpod.ios", category: "AuthorDirectory")

    private struct CachedAuthorEntry: Codable, Equatable {
        var profile: AuthorEntityProfile
        var cachedAt: Date
        var lastAccessedAt: Date
    }

    private struct DiskCacheEnvelope: Codable {
        var schemaVersion: Int
        var entries: [String: CachedAuthorEntry]
    }

    private static var memoryCache: [String: CachedAuthorEntry]?

    public nonisolated static let sharedHostingDomains: Set<String> = AuthorIdentityMatcher.sharedHostingDomains

    public nonisolated static func isSharedHostingDomain(_ rawDomain: String) -> Bool {
        AuthorIdentityMatcher.isSharedHostingDomain(rawDomain)
    }

    private nonisolated static let curatedSeeds: [String: AuthorEntityProfile] = {
        let profiles: [AuthorEntityProfile] = [
            AuthorEntityProfile(
                domain: "paulgraham.com",
                displayName: "Paul Graham",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/paulg",
                feedURL: "https://www.aaronsw.com/2002/feeds/pgessays.rss"
            ),
            AuthorEntityProfile(
                domain: "andymatuschak.org",
                displayName: "Andy Matuschak",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/andy_matuschak",
                feedURL: "https://andymatuschak.org/feed.xml"
            ),
            AuthorEntityProfile(
                domain: "notes.andymatuschak.org",
                displayName: "Andy Matuschak",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/andy_matuschak",
                feedURL: "https://andymatuschak.org/feed.xml"
            ),
            AuthorEntityProfile(
                domain: "stratechery.com",
                displayName: "Ben Thompson",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/benthompson",
                feedURL: "https://stratechery.com/feed/"
            ),
            AuthorEntityProfile(
                domain: "simonwillison.net",
                displayName: "Simon Willison",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/simonw",
                feedURL: "https://simonwillison.net/atom/everything/"
            ),
            AuthorEntityProfile(
                domain: "daringfireball.net",
                displayName: "John Gruber",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/gruber",
                feedURL: "https://daringfireball.net/feeds/main"
            ),
            AuthorEntityProfile(
                domain: "overreacted.io",
                displayName: "Dan Abramov",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/dan_abramov",
                feedURL: "https://overreacted.io/rss.xml"
            ),
            AuthorEntityProfile(
                domain: "danluu.com",
                displayName: "Dan Luu",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/danluu",
                feedURL: "https://danluu.com/atom.xml"
            ),
            AuthorEntityProfile(
                domain: "gwern.net",
                displayName: "Gwern Branwen",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/gwern",
                feedURL: "https://gwern.substack.com/feed"
            ),
            AuthorEntityProfile(
                domain: "patrickcollison.com",
                displayName: "Patrick Collison",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/patrickc",
                feedURL: nil
            ),
            AuthorEntityProfile(
                domain: "kalzumeus.com",
                displayName: "Patrick McKenzie",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/patio11",
                feedURL: "https://www.kalzumeus.com/feed/"
            ),
            AuthorEntityProfile(
                domain: "astralcodexten.com",
                displayName: "Scott Alexander",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/slatestarcodex",
                feedURL: "https://www.astralcodexten.com/feed"
            ),
            AuthorEntityProfile(
                domain: "waitbutwhy.com",
                displayName: "Tim Urban",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/waitbutwhy",
                feedURL: "https://waitbutwhy.com/feed"
            ),
            AuthorEntityProfile(
                domain: "aeon.co",
                displayName: "Aeon",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://aeon.co/feed.rss"
            ),
            AuthorEntityProfile(
                domain: "theatlantic.com",
                displayName: "The Atlantic",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://www.theatlantic.com/feed/all/"
            ),
            AuthorEntityProfile(
                domain: "theguardian.com",
                displayName: "The Guardian",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://www.theguardian.com/news/series/the-long-read/rss"
            ),
            AuthorEntityProfile(
                domain: "newyorker.com",
                displayName: "The New Yorker",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://www.newyorker.com/feed/everything"
            ),
            AuthorEntityProfile(
                domain: "marginalrevolution.com",
                displayName: "Tyler Cowen",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/tylercowen",
                feedURL: "https://marginalrevolution.com/feed"
            ),
            AuthorEntityProfile(
                domain: "paulkrugman.substack.com",
                displayName: "Paul Krugman",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/paulkrugman",
                feedURL: "https://paulkrugman.substack.com/feed"
            ),
            AuthorEntityProfile(
                domain: "quantamagazine.org",
                displayName: "Quanta Magazine",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://www.quantamagazine.org/feed/"
            ),
            AuthorEntityProfile(
                domain: "worksinprogress.co",
                displayName: "Works in Progress",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://worksinprogress.co/feed/"
            ),
            AuthorEntityProfile(
                domain: "craigmod.com",
                displayName: "Craig Mod",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/craigmod",
                feedURL: "https://craigmod.com/index.xml"
            ),
            AuthorEntityProfile(
                domain: "platformer.news",
                displayName: "Casey Newton",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/caseynewton",
                feedURL: nil
            ),
            AuthorEntityProfile(
                domain: "blog.pragmaticengineer.com",
                displayName: "Gergely Orosz",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/GergelyOrosz",
                feedURL: nil
            ),
            AuthorEntityProfile(
                domain: "lennysnewsletter.com",
                displayName: "Lenny Rachitsky",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/lennysan",
                feedURL: nil
            ),
            AuthorEntityProfile(
                domain: "oneusefulthing.org",
                displayName: "Ethan Mollick",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/emollick",
                feedURL: nil
            ),
            AuthorEntityProfile(
                domain: "collabfund.com",
                displayName: "Morgan Housel",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/morganhousel",
                feedURL: "https://collabfund.com/blog/rss/"
            ),
            AuthorEntityProfile(
                domain: "avc.com",
                displayName: "Fred Wilson",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/fredwilson",
                feedURL: "https://avc.com/feed/"
            ),
            AuthorEntityProfile(
                domain: "eladgil.com",
                displayName: "Elad Gil",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/eladgil",
                feedURL: "https://blog.eladgil.com/feed"
            ),
            AuthorEntityProfile(
                domain: "blog.eladgil.com",
                displayName: "Elad Gil",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/eladgil",
                feedURL: "https://blog.eladgil.com/feed"
            )
        ]
        var dict: [String: AuthorEntityProfile] = [:]
        dict.reserveCapacity(profiles.count)
        for profile in profiles {
            dict[profile.domain] = profile
        }
        return dict
    }()

    // MARK: - Domain Normalization & Nonisolated Seed Lookup

    public nonisolated static func normalizedDomain(from raw: String) -> String {
        AuthorIdentityMatcher.normalizedDomain(from: raw)
    }

    public nonisolated static func curatedSeedProfile(forDomain rawDomain: String) -> AuthorEntityProfile? {
        let domain = normalizedDomain(from: rawDomain)
        guard !domain.isEmpty, !isSharedHostingDomain(domain) else { return nil }
        return curatedSeeds[domain]
    }

    public nonisolated static func curatedSeedProfile(forAuthorName name: String) -> AuthorEntityProfile? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let needle = trimmed.lowercased()
        return curatedSeeds.values
            .sorted(by: { $0.domain.count < $1.domain.count })
            .first(where: { $0.displayName.lowercased() == needle })
    }

    // MARK: - MainActor Directory Lookups & Persistence

    public static func profile(forDomain rawDomain: String) -> AuthorEntityProfile? {
        let domain = normalizedDomain(from: rawDomain)
        guard !domain.isEmpty, !isSharedHostingDomain(domain) else { return nil }

        let cache = loadCacheIfNeeded()
        if let cached = cache[domain] {
            if let seed = curatedSeeds[domain] {
                return AuthorEntityProfile(
                    domain: domain,
                    displayName: cached.displayName.isEmpty ? seed.displayName : cached.displayName,
                    isPersonalSite: seed.isPersonalSite,
                    avatarURL: cached.avatarURL ?? seed.avatarURL,
                    feedURL: cached.feedURL ?? seed.feedURL,
                    articles: cached.articles
                )
            }
            return cached
        }
        return curatedSeeds[domain]
    }

    public static func profile(forAuthorName name: String, domain rawDomain: String? = nil) -> AuthorEntityProfile? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let needle = trimmed.lowercased()
        let cache = loadCacheIfNeeded()

        if let rawDomain {
            let cleanDomain = normalizedDomain(from: rawDomain)
            if !cleanDomain.isEmpty {
                let compositeKey = writerCacheKey(domain: cleanDomain, authorName: trimmed)
                if let exactWriter = cache[compositeKey] {
                    return exactWriter
                }
            }
        }

        if let byDomain = profile(forDomain: trimmed) {
            return byDomain
        }

        if let cachedMatch = cache.values
            .sorted(by: { $0.domain.count < $1.domain.count })
            .first(where: { $0.displayName.lowercased() == needle })
        {
            return cachedMatch
        }

        return curatedSeeds.values
            .sorted(by: { $0.domain.count < $1.domain.count })
            .first(where: { $0.displayName.lowercased() == needle })
    }

    private static func writerCacheKey(domain: String, authorName: String) -> String {
        let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(authorName)
        return "writer:\(domain):\(normAuthor)"
    }

    public static func recordWriterProfile(
        domain: String,
        authorName: String,
        profile: AuthorEntityProfile
    ) {
        let cleanDomain = normalizedDomain(from: domain)
        let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(authorName)
        guard !cleanDomain.isEmpty, !normAuthor.isEmpty else { return }

        let key = writerCacheKey(domain: cleanDomain, authorName: authorName)
        var entries = loadCacheEntriesIfNeeded()
        guard entries[key]?.profile != profile else { return }
        let now = Date()
        entries[key] = CachedAuthorEntry(
            profile: profile,
            cachedAt: now,
            lastAccessedAt: now
        )
        let bounded = Self.pruneEntries(entries, now: now)
        memoryCache = bounded
        saveCache(bounded)
    }

    public static func recordDiscovered(
        domain: String,
        displayName: String?,
        avatarURL: String?,
        feedURL: String?,
        isPersonalSite: Bool,
        articles: [AuthorResolvedArticle]? = nil
    ) {
        let normalized = normalizedDomain(from: domain)
        guard !normalized.isEmpty, !isSharedHostingDomain(normalized) else { return }

        var entries = loadCacheEntriesIfNeeded()
        let curated = curatedSeeds[normalized]
        let existing = entries[normalized]?.profile ?? curated

        let cleanedDisplayName: String? = {
            guard let raw = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return nil
            }
            let lower = raw.lowercased()
            if lower == normalized || lower == "www.\(normalized)" {
                return nil
            }
            return raw
        }()

        let cleanedAvatarURL = avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedFeedURL = feedURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedArticles = (articles ?? []).filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let resolvedDisplayName = curated?.displayName ?? cleanedDisplayName ?? existing?.displayName
        let resolvedAvatarURL = cleanedAvatarURL ?? existing?.avatarURL
        let resolvedFeedURL = cleanedFeedURL ?? existing?.feedURL
        let resolvedIsPersonal = curated?.isPersonalSite ?? isPersonalSite
        let resolvedArticles = cleanedArticles.isEmpty ? (existing?.articles ?? []) : cleanedArticles

        guard resolvedDisplayName != nil || resolvedAvatarURL != nil || resolvedFeedURL != nil || !resolvedArticles.isEmpty else {
            return
        }

        let merged = AuthorEntityProfile(
            domain: normalized,
            displayName: resolvedDisplayName ?? normalized,
            isPersonalSite: resolvedIsPersonal,
            avatarURL: resolvedAvatarURL,
            feedURL: resolvedFeedURL,
            articles: resolvedArticles
        )

        guard entries[normalized]?.profile != merged else { return }
        let now = Date()
        entries[normalized] = CachedAuthorEntry(
            profile: merged,
            cachedAt: now,
            lastAccessedAt: now
        )
        let bounded = Self.pruneEntries(entries, now: now)
        memoryCache = bounded
        saveCache(bounded)
    }

    public static func resolveRemote(
        domain rawDomain: String,
        sampleTitle: String? = nil,
        xHandle: String? = nil,
        articleURL: String? = nil,
        refresh: Bool = false
    ) async -> AuthorEntityProfile? {
        let normalized = normalizedDomain(from: rawDomain)
        let isXAuthor = AuthorIdentityMatcher.isXHost(normalized)
        let isSharedHost = AuthorIdentityMatcher.isSharedHostingDomain(normalized)
        let cleanedAuthorHint = sampleTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isWriterDistinctFromDomain = (cleanedAuthorHint?.isEmpty == false)
            && !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: cleanedAuthorHint!, domain: normalized)
        let cleanedHandle = AuthorIdentityMatcher.sanitizeXHandle(xHandle)
            ?? articleURL.flatMap(AuthorIdentityMatcher.extractXHandle(from:))
        guard !normalized.isEmpty else { return nil }
        if isSharedHost && !isXAuthor && (cleanedAuthorHint?.isEmpty ?? true) {
            return nil
        }
        if isXAuthor,
           (cleanedAuthorHint?.isEmpty ?? true),
           cleanedHandle == nil {
            return nil
        }

        let authorLabel = (cleanedAuthorHint?.isEmpty == false) ? cleanedAuthorHint! : (cleanedHandle ?? normalized)

        var components = URLComponents(
            url: LiveServicesManager.apiBaseURL
                .appendingPathComponent("authors")
                .appendingPathComponent("resolve"),
            resolvingAgainstBaseURL: false
        )
        var queryItems = [URLQueryItem(name: "domain", value: normalized)]
        if let cleanedAuthorHint, !cleanedAuthorHint.isEmpty {
            queryItems.append(URLQueryItem(name: "author", value: cleanedAuthorHint))
        }
        if let cleanedHandle {
            queryItems.append(URLQueryItem(name: "handle", value: cleanedHandle))
        }
        if let cleanedURL = articleURL?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanedURL.isEmpty {
            queryItems.append(URLQueryItem(name: "url", value: cleanedURL))
        }
        if refresh {
            queryItems.append(URLQueryItem(name: "refresh", value: "1"))
        }
        components?.queryItems = queryItems
        guard let endpoint = components?.url else {
            return isXAuthor ? nil : profile(forDomain: normalized)
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await ResilientHTTPClient.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                logger.warning("Remote author resolve returned HTTP \(status) for \(normalized, privacy: .public)")
                LiveServicesManager.trackAuthorFeedLoadFailed(
                    domain: normalized,
                    author: authorLabel,
                    reason: "author_resolve_http_error",
                    httpStatus: status >= 0 ? status : nil
                )
                return isXAuthor ? nil : profile(forDomain: normalized)
            }

            let decoded = try JSONDecoder().decode(ResolveEntityResponse.self, from: data)
            let decodedArticles = decoded.articles ?? []
            let resolvedDomain = normalizedDomain(from: decoded.domain ?? normalized)
            let effectiveDomain = resolvedDomain.isEmpty ? normalized : resolvedDomain
            let resolvedDisplayName = decoded.display_name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? authorLabel
            let resolvedAvatar = decoded.avatar_url?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let resolvedFeed = decoded.feed_url?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let avatarSource = (decoded.avatar_source ?? decoded.source ?? "").lowercased()
            let hasVerifiedPersonalPortrait = resolvedAvatar != nil
                && avatarSource != "multi_author_publication"
                && avatarSource != "none"

            // Fail-closed: trust server-verified `is_personal_site` (never assume unknown host is single-author).
            let verifiedPersonalSite = decoded.is_personal_site ?? isXAuthor
            let entityProfile = AuthorEntityProfile(
                domain: effectiveDomain,
                displayName: resolvedDisplayName,
                isPersonalSite: verifiedPersonalSite,
                avatarURL: resolvedAvatar,
                feedURL: resolvedFeed,
                articles: decodedArticles
            )

            if !verifiedPersonalSite || isXAuthor || isWriterDistinctFromDomain {
                recordWriterProfile(
                    domain: effectiveDomain,
                    authorName: resolvedDisplayName,
                    profile: entityProfile
                )
            } else if !isSharedHostingDomain(effectiveDomain) {
                recordDiscovered(
                    domain: effectiveDomain,
                    displayName: resolvedDisplayName,
                    avatarURL: resolvedAvatar,
                    feedURL: resolvedFeed,
                    isPersonalSite: true,
                    articles: decodedArticles
                )
            }

            if (verifiedPersonalSite || hasVerifiedPersonalPortrait),
               let rawAvatar = resolvedAvatar,
               let avatarURL = URL(string: rawAvatar),
               !resolvedDisplayName.isEmpty {
                AuthorAvatarCache.store(url: avatarURL, itemID: "", authorName: resolvedDisplayName)
            }

            if verifiedPersonalSite && !isWriterDistinctFromDomain && !isSharedHostingDomain(effectiveDomain),
               let cached = profile(forDomain: effectiveDomain) {
                return cached
            }

            return entityProfile
        } catch {
            logger.warning("Remote author resolve failed for \(normalized, privacy: .public): \(error.localizedDescription, privacy: .public)")
            LiveServicesManager.trackAuthorFeedLoadFailed(
                domain: normalized,
                author: authorLabel,
                reason: "author_resolve_network_error:\(error.localizedDescription)"
            )
            return isXAuthor ? nil : profile(forDomain: normalized)
        }
    }

    // MARK: - Bounded Disk Cache Storage (24h TTL, Max 200 Entries)

    private static var cacheFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent("author_directory_v2.json", isDirectory: false)
    }

    private static func loadCacheIfNeeded() -> [String: AuthorEntityProfile] {
        let entries = loadCacheEntriesIfNeeded()
        var profiles: [String: AuthorEntityProfile] = [:]
        profiles.reserveCapacity(entries.count)
        for (domain, entry) in entries {
            profiles[domain] = entry.profile
        }
        return profiles
    }

    private static func loadCacheEntriesIfNeeded() -> [String: CachedAuthorEntry] {
        let now = Date()
        if let memoryCache {
            let pruned = pruneEntries(memoryCache, now: now)
            if pruned.count != memoryCache.count {
                self.memoryCache = pruned
                saveCache(pruned)
            }
            return pruned
        }

        let fileURL = cacheFileURL
        if let data = try? Data(contentsOf: fileURL) {
            do {
                let envelope = try JSONDecoder().decode(DiskCacheEnvelope.self, from: data)
                let pruned = pruneEntries(envelope.entries, now: now)
                memoryCache = pruned
                if pruned.count != envelope.entries.count {
                    saveCache(pruned)
                }
                return pruned
            } catch {
                logger.error("Failed to decode AuthorDirectory disk cache: \(error.localizedDescription, privacy: .public)")
            }
        }

        // One-time migration from legacy UserDefaults.standard storage
        if let legacyData = UserDefaults.standard.data(forKey: legacyCacheDefaultsKey) {
            defer { UserDefaults.standard.removeObject(forKey: legacyCacheDefaultsKey) }
            do {
                let decoded = try JSONDecoder().decode([String: AuthorEntityProfile].self, from: legacyData)
                var migrated: [String: CachedAuthorEntry] = [:]
                migrated.reserveCapacity(min(decoded.count, maxCachedEntries))
                for (domain, profile) in decoded where !sharedHostingDomains.contains(domain) {
                    migrated[domain] = CachedAuthorEntry(
                        profile: profile,
                        cachedAt: now,
                        lastAccessedAt: now
                    )
                }
                let bounded = pruneEntries(migrated, now: now)
                memoryCache = bounded
                saveCache(bounded)
                return bounded
            } catch {
                logger.error("Failed to migrate legacy AuthorDirectory cache: \(error.localizedDescription, privacy: .public)")
            }
        }

        memoryCache = [:]
        return [:]
    }

    private static func pruneEntries(
        _ entries: [String: CachedAuthorEntry],
        now: Date
    ) -> [String: CachedAuthorEntry] {
        let live = entries.filter { domain, entry in
            !sharedHostingDomains.contains(domain)
                && now.timeIntervalSince(entry.cachedAt) <= cacheTTLSeconds
        }
        guard live.count > maxCachedEntries else {
            return live
        }
        let sortedKeys = live
            .sorted { lhs, rhs in
                if lhs.value.lastAccessedAt != rhs.value.lastAccessedAt {
                    return lhs.value.lastAccessedAt > rhs.value.lastAccessedAt
                }
                return lhs.value.cachedAt > rhs.value.cachedAt
            }
            .prefix(maxCachedEntries)
        var bounded: [String: CachedAuthorEntry] = [:]
        bounded.reserveCapacity(maxCachedEntries)
        for (key, value) in sortedKeys {
            bounded[key] = value
        }
        return bounded
    }

    private static func saveCache(_ entries: [String: CachedAuthorEntry]) {
        let fileURL = cacheFileURL
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let envelope = DiskCacheEnvelope(schemaVersion: 2, entries: entries)
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            logger.error("Failed to save AuthorDirectory disk cache: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - Remote Resolve DTOs

private struct ResolveEntityRequest: Encodable {
    let domain: String
    let sample_title: String
}

private struct ResolveEntityResponse: Decodable {
    let domain: String?
    let display_name: String?
    let is_personal_site: Bool?
    let avatar_url: String?
    let feed_url: String?
    let source: String?
    let avatar_source: String?
    let articles: [AuthorResolvedArticle]?
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

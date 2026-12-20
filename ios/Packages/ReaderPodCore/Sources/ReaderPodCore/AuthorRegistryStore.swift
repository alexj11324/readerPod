import Foundation
import os
import OSLog

// MARK: - Author Entity Models (Author Registry V2)

public struct AuthorResolvedArticle: Sendable, Equatable, Codable {
    public let title: String
    public let url: String
    public let publishedAt: String?
    public let summary: String?
    public let sourceDomain: String?
    public let sourceName: String?
    public let coverImageURL: String?
    public let readingTimeMinutes: Int?
    public let contentKind: String?
    public let audioURL: String?

    enum CodingKeys: String, CodingKey {
        case title
        case url
        case publishedAt = "published_at"
        case summary
        case sourceDomain = "source_domain"
        case sourceName = "source_name"
        case coverImageURL = "cover_image_url"
        case readingTimeMinutes = "reading_time_minutes"
        case contentKind = "content_kind"
        case audioURL = "audio_url"
    }

    public init(
        title: String,
        url: String,
        publishedAt: String? = nil,
        summary: String? = nil,
        sourceName: String? = nil,
        coverImageURL: String? = nil,
        readingTimeMinutes: Int? = nil,
        sourceDomain: String? = nil,
        contentKind: String? = nil,
        audioURL: String? = nil
    ) {
        self.title = title
        self.url = url
        self.publishedAt = publishedAt
        self.summary = summary
        self.sourceDomain = sourceDomain
        self.sourceName = sourceName
        self.coverImageURL = coverImageURL
        self.readingTimeMinutes = readingTimeMinutes
        self.contentKind = contentKind
        self.audioURL = audioURL
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        url = try container.decode(String.self, forKey: .url)
        publishedAt = try container.decodeIfPresent(String.self, forKey: .publishedAt)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        sourceDomain = try container.decodeIfPresent(String.self, forKey: .sourceDomain)
        sourceName = try container.decodeIfPresent(String.self, forKey: .sourceName)
        coverImageURL = try container.decodeIfPresent(String.self, forKey: .coverImageURL)
        readingTimeMinutes = try container.decodeIfPresent(Int.self, forKey: .readingTimeMinutes)
        contentKind = try container.decodeIfPresent(String.self, forKey: .contentKind)
        audioURL = try container.decodeIfPresent(String.self, forKey: .audioURL)
    }

    /// True per-item domain normalized from `sourceDomain` or the article's own URL host.
    public var resolvedSourceDomain: String {
        if let rawDomain = sourceDomain {
            let normalized = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
            if !normalized.isEmpty { return normalized }
        }
        return AuthorIdentityMatcher.normalizedDomain(from: url)
    }

    /// Canonical lowercased content kind (`"article"`, `"podcast"`, `"newsletter"`, `"x_article"`, `"video"`).
    public var normalizedContentKind: String {
        if let raw = contentKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            return raw
        }
        if let audio = audioURL?.trimmingCharacters(in: .whitespacesAndNewlines), !audio.isEmpty {
            return "podcast"
        }
        return "article"
    }

    public var isPodcast: Bool {
        normalizedContentKind == "podcast"
    }
}

public struct AuthorEntityProfile: Sendable, Equatable, Codable {
    public let authorID: String?
    public let domain: String
    public let displayName: String
    public let isPersonalSite: Bool
    public let avatarURL: String?
    public let feedURL: String?
    public let bio: String?
    public let sameAs: [String]
    public let articles: [AuthorResolvedArticle]
    public let articleCount: Int?
    public let enrichmentStatus: String?
    public let enrichmentLayer: String?
    public let staleWhileRevalidate: Bool
    public let cachedAt: String?
    public let identityConflict: Bool
    public let hasMore: Bool?
    public let nextCursor: String?
    public let contentKinds: [String]?
    public let sourceDomains: [String]?
    public let bibliographyExhausted: Bool?
    /// Server-authoritative destructive-reconciliation revision. Bumps ONLY when works are
    /// removed/corrected (wrong-author healing, identity merge, dedupe suppression,
    /// kind/title authoritative correction). Pure additive discovery never bumps it, so
    /// mid-pagination additions do NOT reset client state. When it changes, local
    /// works/cursors must be discarded and rebuilt — append-only merges otherwise never
    /// surface server-side deletions or corrections.
    public let worksReconcileRevision: Int?

    public var resolvedArticleCount: Int {
        max(articleCount ?? 0, articles.count)
    }

    /// Textual bibliography works (articles, newsletters, verified long-form X Articles, discussions, Q&As — matching the server first-class text kind contract).
    /// Podcast/video appearances are useful supplemental works but must not satisfy the initial
    /// article-discovery target.
    public var writtenWorkCount: Int {
        articles.reduce(0) { count, article in
            ["article", "newsletter", "x_article", "discussion", "qanda"].contains(article.normalizedContentKind) ? count + 1 : count
        }
    }

    /// Counts works hosted on the author's canonical registry domain, excluding cross-platform
    /// posts that happen to be merged into the same verified identity record.
    public var primaryDomainWorkCount: Int {
        let normalizedProfileDomain = AuthorIdentityMatcher.normalizedDomain(from: domain)
        guard !normalizedProfileDomain.isEmpty else { return 0 }
        return articles.filter { $0.resolvedSourceDomain == normalizedProfileDomain }.count
    }

    public var resolvedContentKinds: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for raw in contentKinds ?? [] {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !norm.isEmpty && seen.insert(norm).inserted {
                ordered.append(norm)
            }
        }
        for article in articles {
            let norm = article.normalizedContentKind
            if !norm.isEmpty && seen.insert(norm).inserted {
                ordered.append(norm)
            }
        }
        return ordered
    }

    public var resolvedSourceDomains: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for raw in sourceDomains ?? [] {
            let norm = AuthorIdentityMatcher.normalizedDomain(from: raw)
            if !norm.isEmpty && seen.insert(norm).inserted {
                ordered.append(norm)
            }
        }
        for article in articles {
            let norm = article.resolvedSourceDomain
            if !norm.isEmpty && seen.insert(norm).inserted {
                ordered.append(norm)
            }
        }
        let primary = AuthorIdentityMatcher.normalizedDomain(from: domain)
        if !primary.isEmpty && seen.insert(primary).inserted {
            ordered.insert(primary, at: 0)
        }
        return ordered
    }

    public init(
        authorID: String? = nil,
        domain: String,
        displayName: String,
        isPersonalSite: Bool,
        avatarURL: String? = nil,
        feedURL: String? = nil,
        bio: String? = nil,
        sameAs: [String] = [],
        articles: [AuthorResolvedArticle] = [],
        articleCount: Int? = nil,
        enrichmentStatus: String? = nil,
        enrichmentLayer: String? = nil,
        staleWhileRevalidate: Bool = false,
        cachedAt: String? = nil,
        identityConflict: Bool = false,
        hasMore: Bool? = nil,
        nextCursor: String? = nil,
        contentKinds: [String]? = nil,
        sourceDomains: [String]? = nil,
        bibliographyExhausted: Bool? = nil,
        worksReconcileRevision: Int? = nil
    ) {
        self.authorID = authorID
        self.domain = domain
        self.displayName = displayName
        self.isPersonalSite = isPersonalSite
        self.avatarURL = avatarURL
        self.feedURL = feedURL
        self.bio = bio
        self.sameAs = sameAs
        self.articles = articles
        self.articleCount = articleCount
        self.enrichmentStatus = enrichmentStatus
        self.enrichmentLayer = enrichmentLayer
        self.staleWhileRevalidate = staleWhileRevalidate
        self.cachedAt = cachedAt
        self.identityConflict = identityConflict
        self.hasMore = hasMore
        self.nextCursor = nextCursor
        self.contentKinds = contentKinds
        self.sourceDomains = sourceDomains
        self.bibliographyExhausted = bibliographyExhausted
        self.worksReconcileRevision = worksReconcileRevision
    }

    enum CodingKeys: String, CodingKey {
        case authorID
        case domain
        case displayName
        case isPersonalSite
        case avatarURL
        case feedURL
        case bio
        case sameAs
        case articles
        case articleCount
        case enrichmentStatus
        case enrichmentLayer
        case staleWhileRevalidate
        case cachedAt
        case identityConflict
        case hasMore
        case nextCursor
        case contentKinds
        case sourceDomains
        case bibliographyExhausted
        case worksReconcileRevision
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        authorID = try container.decodeIfPresent(String.self, forKey: .authorID)
        domain = try container.decode(String.self, forKey: .domain)
        displayName = try container.decode(String.self, forKey: .displayName)
        isPersonalSite = try container.decode(Bool.self, forKey: .isPersonalSite)
        avatarURL = try container.decodeIfPresent(String.self, forKey: .avatarURL)
        feedURL = try container.decodeIfPresent(String.self, forKey: .feedURL)
        bio = try container.decodeIfPresent(String.self, forKey: .bio)
        sameAs = try container.decodeIfPresent([String].self, forKey: .sameAs) ?? []
        articles = try container.decodeIfPresent([AuthorResolvedArticle].self, forKey: .articles) ?? []
        articleCount = try container.decodeIfPresent(Int.self, forKey: .articleCount)
        enrichmentStatus = try container.decodeIfPresent(String.self, forKey: .enrichmentStatus)
        enrichmentLayer = try container.decodeIfPresent(String.self, forKey: .enrichmentLayer)
        staleWhileRevalidate = try container.decodeIfPresent(Bool.self, forKey: .staleWhileRevalidate) ?? false
        cachedAt = try container.decodeIfPresent(String.self, forKey: .cachedAt)
        identityConflict = try container.decodeIfPresent(Bool.self, forKey: .identityConflict) ?? false
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore)
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
        contentKinds = try container.decodeIfPresent([String].self, forKey: .contentKinds)
        sourceDomains = try container.decodeIfPresent([String].self, forKey: .sourceDomains)
        bibliographyExhausted = try container.decodeIfPresent(Bool.self, forKey: .bibliographyExhausted)
        worksReconcileRevision = try container.decodeIfPresent(Int.self, forKey: .worksReconcileRevision)
    }
}

// MARK: - Author Registry V2 Wire DTO (`GET /v1/authors/resolve` & `GET /v1/authors/{author_id}`)

public struct AuthorResolveResponseDTO: Sendable, Equatable, Decodable {
    public let authorID: String?
    public let domain: String?
    public let displayName: String?
    public let isPersonalSite: Bool?
    public let avatarURL: String?
    public let avatarSource: String?
    public let avatarLicense: String?
    public let avatarAttribution: String?
    public let feedURL: String?
    public let bio: String?
    public let sameAs: [String]?
    public let articles: [AuthorResolvedArticle]?
    public let articleCount: Int?
    public let source: String?
    public let enrichmentLayer: String?
    public let enrichmentStatus: String?
    public let staleWhileRevalidate: Bool?
    public let cachedAt: String?
    public let identityConflict: Bool?
    public let hasMore: Bool?
    public let nextCursor: String?
    public let contentKinds: [String]?
    public let sourceDomains: [String]?
    public let bibliographyExhausted: Bool?

    enum CodingKeys: String, CodingKey {
        case authorID = "author_id"
        case domain
        case displayName = "display_name"
        case isPersonalSite = "is_personal_site"
        case avatarURL = "avatar_url"
        case avatarSource = "avatar_source"
        case avatarLicense = "avatar_license"
        case avatarAttribution = "avatar_attribution"
        case feedURL = "feed_url"
        case bio
        case sameAs = "same_as"
        case articles
        case articleCount = "article_count"
        case source
        case enrichmentLayer = "enrichment_layer"
        case enrichmentStatus = "enrichment_status"
        case staleWhileRevalidate = "stale_while_revalidate"
        case cachedAt = "cached_at"
        case identityConflict = "identity_conflict"
        case hasMore = "has_more"
        case nextCursor = "next_cursor"
        case contentKinds = "content_kinds"
        case sourceDomains = "source_domains"
        case bibliographyExhausted = "bibliography_exhausted"
    }

    public var hasVerifiedPersonalPortrait: Bool {
        guard let trimmed = avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        let normalizedSource = (avatarSource ?? source ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalizedSource != "multi_author_publication" && normalizedSource != "none"
    }

    public func toEntityProfile(
        fallbackDomain: String,
        fallbackAuthorName: String,
        isXHost: Bool
    ) -> AuthorEntityProfile {
        let resolvedDomain = AuthorIdentityMatcher.normalizedDomain(from: domain ?? fallbackDomain)
        let effectiveDomain = resolvedDomain.isEmpty ? AuthorIdentityMatcher.normalizedDomain(from: fallbackDomain) : resolvedDomain
        let cleanedDisplayName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDisplayName = (cleanedDisplayName?.isEmpty == false ? cleanedDisplayName! : fallbackAuthorName)
        let cleanedAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuthorID = (cleanedAuthorID?.isEmpty == false ? cleanedAuthorID : nil)
        let cleanedAvatar = avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAvatar = (cleanedAvatar?.isEmpty == false ? cleanedAvatar : nil)
        let cleanedFeed = feedURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFeed = (cleanedFeed?.isEmpty == false ? cleanedFeed : nil)
        let cleanedBio = bio?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBio = (cleanedBio?.isEmpty == false ? cleanedBio : nil)
        let decodedArticles = (articles ?? []).filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let verifiedPersonalSite = isPersonalSite ?? isXHost
        let effectiveCount: Int? = {
            if let articleCount {
                return max(articleCount, decodedArticles.count)
            }
            return decodedArticles.isEmpty ? nil : decodedArticles.count
        }()
        let cleanedNextCursor: String? = {
            guard let raw = nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return raw
        }()
        let cleanedKinds: [String]? = {
            guard let rawKinds = contentKinds else { return nil }
            var seen: Set<String> = []
            let normalized = rawKinds.compactMap { raw -> String? in
                let val = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !val.isEmpty, seen.insert(val).inserted else { return nil }
                return val
            }
            return normalized.isEmpty ? nil : normalized
        }()
        let cleanedDomains: [String]? = {
            guard let rawDomains = sourceDomains else { return nil }
            var seen: Set<String> = []
            let normalized = rawDomains.compactMap { raw -> String? in
                let val = AuthorIdentityMatcher.normalizedDomain(from: raw)
                guard !val.isEmpty, seen.insert(val).inserted else { return nil }
                return val
            }
            return normalized.isEmpty ? nil : normalized
        }()

        return AuthorEntityProfile(
            authorID: resolvedAuthorID,
            domain: effectiveDomain,
            displayName: resolvedDisplayName,
            isPersonalSite: verifiedPersonalSite,
            avatarURL: resolvedAvatar,
            feedURL: resolvedFeed,
            bio: resolvedBio,
            sameAs: sameAs ?? [],
            articles: decodedArticles,
            articleCount: effectiveCount,
            enrichmentStatus: enrichmentStatus?.trimmingCharacters(in: .whitespacesAndNewlines),
            enrichmentLayer: enrichmentLayer?.trimmingCharacters(in: .whitespacesAndNewlines),
            staleWhileRevalidate: staleWhileRevalidate ?? false,
            cachedAt: cachedAt?.trimmingCharacters(in: .whitespacesAndNewlines),
            identityConflict: identityConflict ?? false,
            hasMore: hasMore,
            nextCursor: cleanedNextCursor,
            contentKinds: cleanedKinds,
            sourceDomains: cleanedDomains,
            bibliographyExhausted: bibliographyExhausted
        )
    }
}

// MARK: - Paginated Author Works Wire DTO (`GET /v1/authors/{author_id}/articles`)

public struct AuthorArticlesPageResponseDTO: Sendable, Equatable, Decodable {
    public let authorID: String
    public let articles: [AuthorResolvedArticle]
    public let articleCount: Int
    public let returnedCount: Int
    public let cursor: String?
    public let nextCursor: String?
    public let hasMore: Bool
    public let fetchedNewCount: Int?
    public let servedFromCache: Bool?
    public let contentKinds: [String]?
    public let sourceDomains: [String]?
    public let continuationIncomplete: Bool?
    public let retryAfterSeconds: Int?
    public let worksReconcileRevision: Int?

    enum CodingKeys: String, CodingKey {
        case authorID = "author_id"
        case articles
        case articleCount = "article_count"
        case returnedCount = "returned_count"
        case cursor
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
        case fetchedNewCount = "fetched_new_count"
        case servedFromCache = "served_from_cache"
        case contentKinds = "content_kinds"
        case sourceDomains = "source_domains"
        case continuationIncomplete = "continuation_incomplete"
        case retryAfterSeconds = "retry_after_seconds"
        case worksReconcileRevision = "works_reconcile_revision"
    }

    public init(
        authorID: String,
        articles: [AuthorResolvedArticle],
        articleCount: Int,
        returnedCount: Int? = nil,
        cursor: String? = nil,
        nextCursor: String? = nil,
        hasMore: Bool,
        fetchedNewCount: Int? = nil,
        servedFromCache: Bool? = nil,
        contentKinds: [String]? = nil,
        sourceDomains: [String]? = nil,
        continuationIncomplete: Bool? = nil,
        retryAfterSeconds: Int? = nil,
        worksReconcileRevision: Int? = nil
    ) {
        self.authorID = authorID
        self.articles = articles
        self.articleCount = articleCount
        self.returnedCount = returnedCount ?? articles.count
        self.cursor = cursor
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.fetchedNewCount = fetchedNewCount
        self.servedFromCache = servedFromCache
        self.contentKinds = contentKinds
        self.sourceDomains = sourceDomains
        self.continuationIncomplete = continuationIncomplete
        self.retryAfterSeconds = retryAfterSeconds
        self.worksReconcileRevision = worksReconcileRevision
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        authorID = try container.decode(String.self, forKey: .authorID)
        let decodedArticles = try container.decodeIfPresent([AuthorResolvedArticle].self, forKey: .articles) ?? []
        articles = decodedArticles
        articleCount = try container.decodeIfPresent(Int.self, forKey: .articleCount) ?? decodedArticles.count
        returnedCount = try container.decodeIfPresent(Int.self, forKey: .returnedCount) ?? decodedArticles.count
        cursor = try container.decodeIfPresent(String.self, forKey: .cursor)
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        fetchedNewCount = try container.decodeIfPresent(Int.self, forKey: .fetchedNewCount)
        servedFromCache = try container.decodeIfPresent(Bool.self, forKey: .servedFromCache)
        contentKinds = try container.decodeIfPresent([String].self, forKey: .contentKinds)
        sourceDomains = try container.decodeIfPresent([String].self, forKey: .sourceDomains)
        continuationIncomplete = try container.decodeIfPresent(Bool.self, forKey: .continuationIncomplete)
        retryAfterSeconds = try container.decodeIfPresent(Int.self, forKey: .retryAfterSeconds)
        worksReconcileRevision = try container.decodeIfPresent(Int.self, forKey: .worksReconcileRevision)
    }
}

// MARK: - Strict Isolation Author Registry Disk & Memory Cache (v3)

/// Thread-safe, schema-versioned (`author_directory_v3.json`) local cache for Author Registry V2.
///
/// Structural isolation invariants:
/// 1. Primary keys are `"id:<normalized_author_id>"` and `"writer:<domain>:<normalized_author_name>"`.
/// 2. Bare-domain keys (`"<domain>"`) are STRICTLY restricted to verified personal sites (`isPersonalSite == true`)
///    outside shared-hosting domains. Individual contributors on multi-author publications can NEVER be written
///    to or read from a bare-domain key.
/// 3. First load on v3 migrates valid entries from `author_directory_v2.json` (and legacy `UserDefaults`) while
///    explicitly purging every legacy bare-domain entry where `isPersonalSite == false` or the host is shared.
public final class AuthorRegistryCacheStore: Sendable {
    public static let currentSchemaVersion = 3
    public static let v3Filename = "author_directory_v3.json"
    public static let legacyV2Filename = "author_directory_v2.json"
    public static let legacyDefaultsKey = "readerpod.authorDirectory.cache.v2"

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "AuthorRegistryCacheStore")

    public struct CachedAuthorEntry: Codable, Equatable, Sendable {
        public var profile: AuthorEntityProfile
        public var cachedAt: Date
        public var lastAccessedAt: Date

        public init(profile: AuthorEntityProfile, cachedAt: Date, lastAccessedAt: Date) {
            self.profile = profile
            self.cachedAt = cachedAt
            self.lastAccessedAt = lastAccessedAt
        }
    }

    public struct DiskCacheEnvelope: Codable, Equatable, Sendable {
        public var schemaVersion: Int
        public var entries: [String: CachedAuthorEntry]

        public init(schemaVersion: Int, entries: [String: CachedAuthorEntry]) {
            self.schemaVersion = schemaVersion
            self.entries = entries
        }
    }

    private let cacheDirectory: URL
    private let curatedSeeds: [String: AuthorEntityProfile]
    private let cacheTTLSeconds: TimeInterval
    private let maxCachedEntries: Int
    private let migrateLegacyDefaults: Bool
    private let stateLock = OSAllocatedUnfairLock<[String: CachedAuthorEntry]?>(initialState: nil)

    public init(
        cacheDirectory: URL,
        curatedSeeds: [String: AuthorEntityProfile] = [:],
        cacheTTLSeconds: TimeInterval = 24 * 60 * 60,
        maxCachedEntries: Int = 200,
        migrateLegacyDefaults: Bool = false
    ) {
        self.cacheDirectory = cacheDirectory
        self.curatedSeeds = curatedSeeds
        self.cacheTTLSeconds = cacheTTLSeconds
        self.maxCachedEntries = maxCachedEntries
        self.migrateLegacyDefaults = migrateLegacyDefaults
    }

    public var v3FileURL: URL {
        cacheDirectory.appendingPathComponent(Self.v3Filename, isDirectory: false)
    }

    public var legacyV2FileURL: URL {
        cacheDirectory.appendingPathComponent(Self.legacyV2Filename, isDirectory: false)
    }

    // MARK: - Key Builders

    public static func authorIDCacheKey(_ authorID: String) -> String? {
        let cleaned = authorID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }
        return "id:\(cleaned)"
    }

    public static func writerCacheKey(domain: String, authorName: String) -> String? {
        let cleanDomain = AuthorIdentityMatcher.normalizedDomain(from: domain)
        let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(authorName)
        guard !cleanDomain.isEmpty, !normAuthor.isEmpty else { return nil }
        return "writer:\(cleanDomain):\(normAuthor)"
    }

    public static func isBareDomainKey(_ key: String) -> Bool {
        !key.hasPrefix("id:") && !key.hasPrefix("writer:")
    }

    // MARK: - Strict Lookups

    /// Signal-driven check returning `true` when the local cache has already observed either
    /// a non-personal-site writer (`isPersonalSite == false`) or 2+ distinct writers on `rawDomain`.
    public func hasMultiAuthorSignal(forDomain rawDomain: String, now: Date = Date()) -> Bool {
        let domain = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !domain.isEmpty else { return false }
        let entries = loadEntries(now: now)
        let prefix = "writer:\(domain):"
        var distinctWriterKeys = Set<String>()
        for (key, entry) in entries where key.hasPrefix(prefix) {
            if !entry.profile.isPersonalSite {
                return true
            }
            distinctWriterKeys.insert(key)
            if distinctWriterKeys.count >= 2 {
                return true
            }
        }
        return false
    }

    /// Bare-domain lookup — ONLY returns verified personal sites (`isPersonalSite == true`) or
    /// curated personal-site seeds. NEVER returns a multi-author writer or non-personal publication.
    public func profile(forDomain rawDomain: String, now: Date = Date()) -> AuthorEntityProfile? {
        let domain = AuthorIdentityMatcher.normalizedDomain(from: rawDomain)
        guard !domain.isEmpty, !AuthorIdentityMatcher.isSharedHostingDomain(domain) else { return nil }

        let seed = curatedSeeds[domain]
        if let seed, !seed.isPersonalSite {
            return nil
        }

        let entries = loadEntries(now: now)
        if let cached = entries[domain]?.profile, cached.isPersonalSite {
            if let seed, seed.isPersonalSite {
                return mergePersonalProfile(cached: cached, seed: seed, domain: domain)
            }
            return cached
        }

        if let seed, seed.isPersonalSite {
            return seed
        }
        return nil
    }

    /// Strict canonical Author Registry V2 lookup:
    /// 1. `authorID` (`"id:<author_id>"`)
    /// 2. Composite writer key (`"writer:<domain>:<normalized_author_name>"`)
    /// 3. Exact normalized `displayName` match in cache (preferring same domain) or curated seeds
    /// 4. Bare-domain fallback via `profile(forDomain:)` ONLY when `authorName` is empty or matches the
    ///    site domain AND the entry has `isPersonalSite == true`.
    public func profile(
        forAuthorID authorID: String? = nil,
        authorName: String? = nil,
        domain rawDomain: String? = nil,
        now: Date = Date()
    ) -> AuthorEntityProfile? {
        let trimmedAuthor = authorName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(trimmedAuthor)
        let cleanDomain = rawDomain.map(AuthorIdentityMatcher.normalizedDomain(from:)) ?? ""
        let entries = loadEntries(now: now)

        // 1. Primary lookup by canonical author_id
        if let rawID = authorID, let idKey = Self.authorIDCacheKey(rawID),
           let byID = entries[idKey]?.profile {
            let domainForCompatibility = !cleanDomain.isEmpty ? cleanDomain : byID.domain
            if Self.isNameCompatibleWithRequested(
                requestedRaw: trimmedAuthor,
                requestedNormalized: normAuthor,
                candidateDisplayName: byID.displayName,
                domain: domainForCompatibility
            ) {
                return byID
            }
        }

        // 2. Composite writer key ("writer:<domain>:<normalized_author_name>")
        if !cleanDomain.isEmpty, !normAuthor.isEmpty,
           let writerKey = Self.writerCacheKey(domain: cleanDomain, authorName: trimmedAuthor),
           let exactWriter = entries[writerKey]?.profile {
            return exactWriter
        }

        // 3. Exact normalized displayName match in cache (strictly rejecting conflicting authorIDs
        //    or unrelated domains not verified in resolvedSourceDomains / sameAs)
        if !normAuthor.isEmpty {
            let requestedIDLower = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let matchingCached = entries.values
                .map(\.profile)
                .filter { candidate in
                    guard AuthorIdentityMatcher.normalizedAuthorName(candidate.displayName) == normAuthor else {
                        return false
                    }
                    if !requestedIDLower.isEmpty,
                       let candID = candidate.authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       !candID.isEmpty,
                       candID != requestedIDLower {
                        return false
                    }
                    if !cleanDomain.isEmpty {
                        let candidateDomains = Set(candidate.resolvedSourceDomains)
                        let sameAsDomains = Set(candidate.sameAs.map(AuthorIdentityMatcher.normalizedDomain(from:)).filter { !$0.isEmpty })
                        if !candidateDomains.contains(cleanDomain) && !sameAsDomains.contains(cleanDomain) {
                            return false
                        }
                    }
                    return true
                }
                .sorted { lhs, rhs in
                    let lhsDomainMatch = !cleanDomain.isEmpty && AuthorIdentityMatcher.normalizedDomain(from: lhs.domain) == cleanDomain
                    let rhsDomainMatch = !cleanDomain.isEmpty && AuthorIdentityMatcher.normalizedDomain(from: rhs.domain) == cleanDomain
                    if lhsDomainMatch != rhsDomainMatch { return lhsDomainMatch }
                    if lhs.articles.count != rhs.articles.count { return lhs.articles.count > rhs.articles.count }
                    return lhs.domain.count < rhs.domain.count
                }
            if let bestCached = matchingCached.first {
                return bestCached
            }

            // Exact normalized displayName match in curated seeds (scoped by domain when provided)
            let matchingSeed = curatedSeeds.values
                .filter { seed in
                    guard AuthorIdentityMatcher.normalizedAuthorName(seed.displayName) == normAuthor else {
                        return false
                    }
                    if !cleanDomain.isEmpty {
                        let seedDomain = AuthorIdentityMatcher.normalizedDomain(from: seed.domain)
                        return seedDomain == cleanDomain
                    }
                    return true
                }
                .sorted { lhs, rhs in
                    let lhsDomainMatch = !cleanDomain.isEmpty && AuthorIdentityMatcher.normalizedDomain(from: lhs.domain) == cleanDomain
                    let rhsDomainMatch = !cleanDomain.isEmpty && AuthorIdentityMatcher.normalizedDomain(from: rhs.domain) == cleanDomain
                    if lhsDomainMatch != rhsDomainMatch { return lhsDomainMatch }
                    return lhs.domain.count < rhs.domain.count
                }
                .first
            if let matchingSeed {
                return matchingSeed
            }
        }

        // 4. Strictly guarded bare-domain fallback: ONLY when authorName is empty or matches the site domain
        //    AND the resolved entry is a verified personal site (`isPersonalSite == true`).
        let effectiveDomain: String = {
            if !cleanDomain.isEmpty { return cleanDomain }
            if trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ") {
                return AuthorIdentityMatcher.normalizedDomain(from: trimmedAuthor)
            }
            return ""
        }()

        guard !effectiveDomain.isEmpty else { return nil }
        let isRawDomainAuthor = trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ")
        let authorAllowsDomainFallback = normAuthor.isEmpty
            || isRawDomainAuthor
            || AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: trimmedAuthor, domain: effectiveDomain)

        guard authorAllowsDomainFallback,
              let personalProfile = profile(forDomain: effectiveDomain, now: now),
              personalProfile.isPersonalSite else {
            return nil
        }

        if !normAuthor.isEmpty && !isRawDomainAuthor {
            guard Self.isNameCompatibleWithRequested(
                requestedRaw: trimmedAuthor,
                requestedNormalized: normAuthor,
                candidateDisplayName: personalProfile.displayName,
                domain: effectiveDomain
            ) else {
                return nil
            }
        }

        return personalProfile
    }

    // MARK: - Strict Writes

    /// Records a verified personal-site profile under its bare domain key (and optional `"id:<author_id>"`).
    /// HARD GUARD: `guard isPersonalSite else { return }` — NEVER writes individual writers from
    /// multi-author sites under a bare domain key!
    public func recordDiscovered(
        domain: String,
        displayName: String?,
        avatarURL: String?,
        feedURL: String?,
        isPersonalSite: Bool,
        articles: [AuthorResolvedArticle]? = nil,
        authorID: String? = nil,
        bio: String? = nil,
        sameAs: [String]? = nil,
        articleCount: Int? = nil,
        enrichmentStatus: String? = nil,
        enrichmentLayer: String? = nil,
        staleWhileRevalidate: Bool = false,
        cachedAt: String? = nil,
        identityConflict: Bool = false,
        hasMore: Bool? = nil,
        nextCursor: String? = nil,
        contentKinds: [String]? = nil,
        sourceDomains: [String]? = nil,
        bibliographyExhausted: Bool? = nil,
        now: Date = Date()
    ) {
        guard isPersonalSite else { return }

        let normalized = AuthorIdentityMatcher.normalizedDomain(from: domain)
        guard !normalized.isEmpty, !AuthorIdentityMatcher.isSharedHostingDomain(normalized) else { return }

        let curated = curatedSeeds[normalized]
        if let curated, !curated.isPersonalSite {
            return
        }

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

        let cleanedAuthorID = Self.trimmedNonEmpty(authorID)
        let cleanedAvatarURL = Self.trimmedNonEmpty(avatarURL)
        let cleanedFeedURL = Self.trimmedNonEmpty(feedURL)
        let cleanedBio = Self.trimmedNonEmpty(bio)
        let cleanedArticles = (articles ?? []).filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let entriesToPersist: [String: CachedAuthorEntry]? = stateLock.withLock { state in
            var entries = loadEntriesLocked(&state, now: now)
            let existing = entries[normalized]?.profile ?? curated

            let resolvedAuthorID = cleanedAuthorID ?? existing?.authorID
            let resolvedDisplayName = curated?.displayName ?? cleanedDisplayName ?? existing?.displayName
            let resolvedAvatarURL = cleanedAvatarURL ?? existing?.avatarURL
            let resolvedFeedURL = cleanedFeedURL ?? existing?.feedURL
            let resolvedBio = cleanedBio ?? existing?.bio
            let resolvedSameAs = (sameAs?.isEmpty == false ? sameAs! : (existing?.sameAs ?? []))
            let resolvedArticles = cleanedArticles.isEmpty ? (existing?.articles ?? []) : cleanedArticles
            let resolvedArticleCount: Int? = {
                if let articleCount {
                    return max(articleCount, resolvedArticles.count)
                }
                if let existingCount = existing?.articleCount {
                    return max(existingCount, resolvedArticles.count)
                }
                return resolvedArticles.isEmpty ? nil : resolvedArticles.count
            }()
            let resolvedStatus = Self.trimmedNonEmpty(enrichmentStatus) ?? existing?.enrichmentStatus
            let resolvedLayer = Self.trimmedNonEmpty(enrichmentLayer) ?? existing?.enrichmentLayer
            let resolvedCachedAt = Self.trimmedNonEmpty(cachedAt) ?? existing?.cachedAt
            let resolvedHasMore = hasMore ?? existing?.hasMore
            let resolvedNextCursor = hasMore != nil
                ? Self.trimmedNonEmpty(nextCursor)
                : (Self.trimmedNonEmpty(nextCursor) ?? existing?.nextCursor)
            let resolvedContentKinds = Self.mergeDistinctNormalizedKinds(
                existing: existing?.contentKinds,
                incoming: contentKinds,
                articles: resolvedArticles
            )
            let resolvedSourceDomains = Self.mergeDistinctNormalizedDomains(
                existing: existing?.sourceDomains,
                incoming: sourceDomains,
                articles: resolvedArticles
            )
            let resolvedBibliographyExhausted = bibliographyExhausted ?? existing?.bibliographyExhausted

            guard resolvedAuthorID != nil
                || resolvedDisplayName != nil
                || resolvedAvatarURL != nil
                || resolvedFeedURL != nil
                || !resolvedArticles.isEmpty else {
                return nil
            }

            let merged = AuthorEntityProfile(
                authorID: resolvedAuthorID,
                domain: normalized,
                displayName: resolvedDisplayName ?? normalized,
                isPersonalSite: true,
                avatarURL: resolvedAvatarURL,
                feedURL: resolvedFeedURL,
                bio: resolvedBio,
                sameAs: resolvedSameAs,
                articles: resolvedArticles,
                articleCount: resolvedArticleCount,
                enrichmentStatus: resolvedStatus,
                enrichmentLayer: resolvedLayer,
                staleWhileRevalidate: staleWhileRevalidate,
                cachedAt: resolvedCachedAt,
                identityConflict: identityConflict,
                hasMore: resolvedHasMore,
                nextCursor: resolvedNextCursor,
                contentKinds: resolvedContentKinds,
                sourceDomains: resolvedSourceDomains,
                bibliographyExhausted: resolvedBibliographyExhausted,
                worksReconcileRevision: existing?.worksReconcileRevision
            )

            var didChange = false
            if entries[normalized]?.profile != merged {
                entries[normalized] = CachedAuthorEntry(profile: merged, cachedAt: now, lastAccessedAt: now)
                didChange = true
            }
            if let resolvedAuthorID, let idKey = Self.authorIDCacheKey(resolvedAuthorID),
               entries[idKey]?.profile != merged {
                entries[idKey] = CachedAuthorEntry(profile: merged, cachedAt: now, lastAccessedAt: now)
                didChange = true
            }

            guard didChange else { return nil }
            let bounded = pruneEntries(entries, now: now)
            state = bounded
            return bounded
        }

        if let entriesToPersist {
            saveCache(entriesToPersist)
        }
    }

    /// Records an individual writer profile under `"writer:<domain>:<normalized_author_name>"`
    /// and (when present) `"id:<author_id>"`. NEVER writes to a bare domain key.
    public func recordWriterProfile(
        domain: String,
        authorName: String,
        authorID: String? = nil,
        profile: AuthorEntityProfile,
        now: Date = Date()
    ) {
        let cleanDomain = AuthorIdentityMatcher.normalizedDomain(from: domain.isEmpty ? profile.domain : domain)
        let writerKey = Self.writerCacheKey(domain: cleanDomain, authorName: authorName)
        let effectiveAuthorID = Self.trimmedNonEmpty(authorID) ?? Self.trimmedNonEmpty(profile.authorID)
        let idKey = effectiveAuthorID.flatMap(Self.authorIDCacheKey)

        guard writerKey != nil || idKey != nil else { return }

        let entriesToPersist: [String: CachedAuthorEntry]? = stateLock.withLock { state in
            var entries = loadEntriesLocked(&state, now: now)
            let existing = (idKey.flatMap { entries[$0]?.profile }) ?? (writerKey.flatMap { entries[$0]?.profile })
            let merged = Self.mergeWriterProfile(incoming: profile, existing: existing, effectiveAuthorID: effectiveAuthorID, cleanDomain: cleanDomain)

            var didChange = false
            if let writerKey, entries[writerKey]?.profile != merged {
                entries[writerKey] = CachedAuthorEntry(profile: merged, cachedAt: now, lastAccessedAt: now)
                didChange = true
            }
            if let idKey, entries[idKey]?.profile != merged {
                entries[idKey] = CachedAuthorEntry(profile: merged, cachedAt: now, lastAccessedAt: now)
                didChange = true
            }
            guard didChange else { return nil }
            let bounded = pruneEntries(entries, now: now)
            state = bounded
            return bounded
        }

        if let entriesToPersist {
            saveCache(entriesToPersist)
        }
    }

    /// Non-destructive Frame-0 hydration for Discover cards and `/v1/extract` responses.
    /// Immediately indexes `authorID` + `avatarURL` + `(domain, authorName)` without clobbering
    /// already-cached articles/feeds and without ever poisoning a multi-author bare domain key.
    public func hydrateFrameZeroAuthor(
        authorID: String?,
        authorName: String?,
        domain rawDomain: String?,
        avatarURL: String?,
        now: Date = Date()
    ) {
        let cleanedID = Self.trimmedNonEmpty(authorID)
        let cleanedName = Self.trimmedNonEmpty(authorName)
        let cleanDomain = rawDomain.map(AuthorIdentityMatcher.normalizedDomain(from:)) ?? ""
        let cleanedAvatar: String? = {
            guard let raw = Self.trimmedNonEmpty(avatarURL),
                  let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else {
                return nil
            }
            return raw
        }()

        guard cleanedID != nil || cleanedAvatar != nil else { return }
        guard cleanedName != nil || cleanedID != nil else { return }

        let curatedPersonal = (!cleanDomain.isEmpty && curatedSeeds[cleanDomain]?.isPersonalSite == true)
            ? curatedSeeds[cleanDomain]
            : nil
        let isCuratedPersonalMatch: Bool = {
            guard let curatedPersonal else { return false }
            guard let cleanedName else { return true }
            return AuthorIdentityMatcher.normalizedAuthorName(cleanedName) == AuthorIdentityMatcher.normalizedAuthorName(curatedPersonal.displayName)
                || AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: cleanedName, domain: cleanDomain)
        }()

        if isCuratedPersonalMatch {
            recordDiscovered(
                domain: cleanDomain,
                displayName: cleanedName ?? curatedPersonal?.displayName,
                avatarURL: cleanedAvatar,
                feedURL: nil,
                isPersonalSite: true,
                authorID: cleanedID,
                now: now
            )
            return
        }

        let effectiveName = cleanedName ?? cleanDomain
        guard !effectiveName.isEmpty else { return }
        let profile = AuthorEntityProfile(
            authorID: cleanedID,
            domain: cleanDomain,
            displayName: effectiveName,
            isPersonalSite: false,
            avatarURL: cleanedAvatar
        )
        recordWriterProfile(
            domain: cleanDomain,
            authorName: effectiveName,
            authorID: cleanedID,
            profile: profile,
            now: now
        )
    }

    /// Appends a paginated page from `GET /v1/authors/{author_id}/articles` into the local v3 cache,
    /// deduplicating by canonical URL, advancing cursor metadata when `updatePaginationCursor == true`
    /// (for unfiltered `"all"` pagination), and strictly preserving multi-author isolation invariants.
    @discardableResult
    public func appendPaginatedArticles(
        authorID: String,
        domain: String? = nil,
        authorName: String? = nil,
        page: AuthorArticlesPageResponseDTO,
        updatePaginationCursor: Bool = true,
        now: Date = Date()
    ) -> AuthorEntityProfile? {
        let effectiveID = Self.trimmedNonEmpty(page.authorID) ?? Self.trimmedNonEmpty(authorID)
        guard let effectiveID, let idKey = Self.authorIDCacheKey(effectiveID) else {
            return nil
        }

        let cleanDomain = domain.map(AuthorIdentityMatcher.normalizedDomain(from:)) ?? ""
        let cleanAuthorName = Self.trimmedNonEmpty(authorName)
        let requestedWriterKey: String? = {
            guard !cleanDomain.isEmpty, let cleanAuthorName else { return nil }
            return Self.writerCacheKey(domain: cleanDomain, authorName: cleanAuthorName)
        }()

        let validIncoming = page.articles.filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let result: (profile: AuthorEntityProfile, entriesToPersist: [String: CachedAuthorEntry]?)? = stateLock.withLock { state in
            var entries = loadEntriesLocked(&state, now: now)

            let existingByID = entries[idKey]?.profile
            let existingByWriter = requestedWriterKey.flatMap { entries[$0]?.profile }
            let existingPersonalByDomain: AuthorEntityProfile? = {
                guard !cleanDomain.isEmpty,
                      !AuthorIdentityMatcher.isSharedHostingDomain(cleanDomain),
                      let candidate = entries[cleanDomain]?.profile,
                      candidate.isPersonalSite else {
                    return nil
                }
                if let candidateID = Self.trimmedNonEmpty(candidate.authorID),
                   candidateID.caseInsensitiveCompare(effectiveID) == .orderedSame {
                    return candidate
                }
                if let cleanAuthorName,
                   Self.isAuthorNameCompatible(requested: cleanAuthorName, candidate: candidate.displayName) {
                    return candidate
                }
                return nil
            }()

            let existing = existingByID ?? existingByWriter ?? existingPersonalByDomain
            guard existing != nil || cleanAuthorName != nil || !cleanDomain.isEmpty else {
                return nil
            }

            // Server-authoritative revision invalidation: when the works revision changes,
            // the server has removed/corrected/reconciled works (wrong-author healing,
            // identity merges, dedupe). Append-only merges can never surface those deletions,
            // so the locally cached works and pagination cursor must be discarded and rebuilt
            // from the authoritative first page. A nil incoming revision (older server) keeps
            // legacy append behavior; identical revisions merge as before.
            let revisionChanged: Bool = {
                guard let incomingRevision = page.worksReconcileRevision else { return false }
                // Legacy caches carry no revision at all — exactly the population that needs
                // wrong-author destructive healing. A first server revision against a nil
                // legacy cache IS a revision change: reset and rebuild rather than append
                // onto possibly poisoned works.
                guard let existingRevision = existing?.worksReconcileRevision else { return true }
                return incomingRevision != existingRevision
            }()
            let baseArticles = revisionChanged ? [] : (existing?.articles ?? [])
            let mergedArticles = Self.mergeDeduplicatedArticles(existing: baseArticles, incoming: validIncoming)

            let baseDomain: String = {
                if let existingDomain = existing?.domain, !existingDomain.isEmpty {
                    return existingDomain
                }
                if !cleanDomain.isEmpty {
                    return cleanDomain
                }
                return mergedArticles.first?.resolvedSourceDomain ?? ""
            }()
            let baseDisplayName = existing?.displayName ?? cleanAuthorName ?? baseDomain
            let isPersonal = existing?.isPersonalSite ?? false

            let resolvedArticleCount = revisionChanged
                ? max(page.articleCount, mergedArticles.count)
                : max(
                    existing?.articleCount ?? 0,
                    page.articleCount,
                    mergedArticles.count
                )
            let resolvedHasMore = updatePaginationCursor ? page.hasMore : existing?.hasMore
            let resolvedNextCursor = updatePaginationCursor
                ? Self.trimmedNonEmpty(page.nextCursor)
                : (revisionChanged ? nil : existing?.nextCursor)
            let resolvedContentKinds = Self.mergeDistinctNormalizedKinds(
                existing: existing?.contentKinds,
                incoming: page.contentKinds,
                articles: mergedArticles
            )
            let resolvedSourceDomains = Self.mergeDistinctNormalizedDomains(
                existing: existing?.sourceDomains,
                incoming: page.sourceDomains,
                articles: mergedArticles
            )

            let updated = AuthorEntityProfile(
                authorID: effectiveID,
                domain: baseDomain,
                displayName: baseDisplayName,
                isPersonalSite: isPersonal,
                avatarURL: existing?.avatarURL,
                feedURL: existing?.feedURL,
                bio: existing?.bio,
                sameAs: existing?.sameAs ?? [],
                articles: mergedArticles,
                articleCount: resolvedArticleCount,
                enrichmentStatus: existing?.enrichmentStatus,
                enrichmentLayer: existing?.enrichmentLayer,
                staleWhileRevalidate: existing?.staleWhileRevalidate ?? false,
                cachedAt: existing?.cachedAt,
                identityConflict: existing?.identityConflict ?? false,
                hasMore: resolvedHasMore,
                nextCursor: resolvedNextCursor,
                contentKinds: resolvedContentKinds,
                sourceDomains: resolvedSourceDomains,
                bibliographyExhausted: existing?.bibliographyExhausted,
                worksReconcileRevision: page.worksReconcileRevision ?? existing?.worksReconcileRevision
            )

            var didChange = false
            let newEntry = CachedAuthorEntry(profile: updated, cachedAt: now, lastAccessedAt: now)

            if entries[idKey]?.profile != updated {
                entries[idKey] = newEntry
                didChange = true
            }

            var targetWriterKeys: Set<String> = []
            if let requestedWriterKey {
                targetWriterKeys.insert(requestedWriterKey)
            }
            if let canonicalWriterKey = Self.writerCacheKey(domain: baseDomain, authorName: baseDisplayName),
               !isPersonal || entries[canonicalWriterKey] != nil {
                targetWriterKeys.insert(canonicalWriterKey)
            }
            for wKey in targetWriterKeys where entries[wKey]?.profile != updated {
                entries[wKey] = newEntry
                didChange = true
            }

            // Strictly update bare-domain key ONLY for verified personal sites (never multi-author sites)
            if isPersonal,
               !baseDomain.isEmpty,
               !AuthorIdentityMatcher.isSharedHostingDomain(baseDomain),
               (curatedSeeds[baseDomain]?.isPersonalSite ?? true),
               entries[baseDomain]?.profile != updated {
                entries[baseDomain] = newEntry
                didChange = true
            }

            guard didChange else {
                return (updated, nil)
            }
            let bounded = pruneEntries(entries, now: now)
            state = bounded
            return (updated, bounded)
        }

        if let entriesToPersist = result?.entriesToPersist {
            saveCache(entriesToPersist)
        }
        return result?.profile
    }

    public static func canonicalArticleURLKey(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard var components = URLComponents(string: trimmed) else {
            return trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        components.scheme = components.scheme?.lowercased()
        if let host = components.host?.lowercased() {
            components.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter { item in
                let name = item.name.lowercased()
                return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid" && name != "ref"
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        var result = (components.string ?? trimmed).lowercased()
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    public func clearCache() {
        stateLock.withLock { state in
            state = [:]
        }
        try? FileManager.default.removeItem(at: v3FileURL)
        try? FileManager.default.removeItem(at: legacyV2FileURL)
    }

    // MARK: - Internal Loading, v2 -> v3 Migration & Poison Purge

    private func loadEntries(now: Date) -> [String: CachedAuthorEntry] {
        let (loaded, needsSave) = stateLock.withLock { state in
            loadEntriesWithDirtyFlagLocked(&state, now: now)
        }
        if needsSave {
            saveCache(loaded)
        }
        return loaded
    }

    private func loadEntriesLocked(
        _ state: inout [String: CachedAuthorEntry]?,
        now: Date
    ) -> [String: CachedAuthorEntry] {
        loadEntriesWithDirtyFlagLocked(&state, now: now).entries
    }

    private func loadEntriesWithDirtyFlagLocked(
        _ state: inout [String: CachedAuthorEntry]?,
        now: Date
    ) -> (entries: [String: CachedAuthorEntry], needsSave: Bool) {
        if let cached = state {
            let pruned = pruneEntries(cached, now: now)
            if pruned.count != cached.count {
                state = pruned
                return (pruned, true)
            }
            return (pruned, false)
        }

        // 1. Primary v3 disk cache
        if let data = try? Data(contentsOf: v3FileURL) {
            do {
                let envelope = try JSONDecoder().decode(DiskCacheEnvelope.self, from: data)
                let sanitized = sanitizeAndPrune(envelope.entries, now: now)
                state = sanitized
                let needsSave = envelope.schemaVersion < Self.currentSchemaVersion || sanitized.count != envelope.entries.count
                return (sanitized, needsSave)
            } catch {
                Self.logger.error("Failed to decode AuthorDirectory v3 cache: \(error.localizedDescription, privacy: .public)")
            }
        }

        // 2. One-time v2 -> v3 migration: explicitly PURGE any poisoned bare-domain entry where isPersonalSite == false
        if let v2Data = try? Data(contentsOf: legacyV2FileURL) {
            defer { try? FileManager.default.removeItem(at: legacyV2FileURL) }
            do {
                let v2Envelope = try JSONDecoder().decode(DiskCacheEnvelope.self, from: v2Data)
                let migrated = migrateLegacyEntries(v2Envelope.entries, now: now)
                state = migrated
                return (migrated, true)
            } catch {
                Self.logger.error("Failed to migrate AuthorDirectory v2 disk cache: \(error.localizedDescription, privacy: .public)")
            }
        }

        // 3. One-time migration from legacy UserDefaults.standard storage (also purges non-personal bare-domain entries)
        if migrateLegacyDefaults,
           let legacyData = UserDefaults.standard.data(forKey: Self.legacyDefaultsKey) {
            defer { UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey) }
            do {
                let decoded = try JSONDecoder().decode([String: AuthorEntityProfile].self, from: legacyData)
                var wrapped: [String: CachedAuthorEntry] = [:]
                wrapped.reserveCapacity(decoded.count)
                for (key, profile) in decoded {
                    wrapped[key] = CachedAuthorEntry(profile: profile, cachedAt: now, lastAccessedAt: now)
                }
                let migrated = migrateLegacyEntries(wrapped, now: now)
                state = migrated
                return (migrated, true)
            } catch {
                Self.logger.error("Failed to migrate legacy UserDefaults AuthorDirectory cache: \(error.localizedDescription, privacy: .public)")
            }
        }

        state = [:]
        return ([:], false)
    }

    private func migrateLegacyEntries(
        _ legacyEntries: [String: CachedAuthorEntry],
        now: Date
    ) -> [String: CachedAuthorEntry] {
        var migrated: [String: CachedAuthorEntry] = [:]
        migrated.reserveCapacity(min(legacyEntries.count, maxCachedEntries))

        for (key, entry) in legacyEntries {
            guard isAllowedCacheEntry(key: key, entry: entry, now: now) else {
                continue
            }
            migrated[key] = entry
            if let authorID = entry.profile.authorID,
               let idKey = Self.authorIDCacheKey(authorID),
               migrated[idKey] == nil {
                migrated[idKey] = entry
            }
        }
        return pruneEntries(migrated, now: now)
    }

    private func sanitizeAndPrune(
        _ entries: [String: CachedAuthorEntry],
        now: Date
    ) -> [String: CachedAuthorEntry] {
        let valid = entries.filter { key, entry in
            isAllowedCacheEntry(key: key, entry: entry, now: now)
        }
        return pruneEntries(valid, now: now)
    }

    private func isAllowedCacheEntry(
        key: String,
        entry: CachedAuthorEntry,
        now: Date
    ) -> Bool {
        guard now.timeIntervalSince(entry.cachedAt) <= cacheTTLSeconds else {
            return false
        }
        if Self.isBareDomainKey(key) {
            let normalizedKey = AuthorIdentityMatcher.normalizedDomain(from: key)
            guard !normalizedKey.isEmpty,
                  !AuthorIdentityMatcher.isSharedHostingDomain(normalizedKey),
                  entry.profile.isPersonalSite else {
                // EXPLICIT PURGE of any poisoned bare-domain entry (e.g. non-personal multi-author site).
                return false
            }
            if let seed = curatedSeeds[normalizedKey], !seed.isPersonalSite {
                return false
            }
        }
        return true
    }

    private func pruneEntries(
        _ entries: [String: CachedAuthorEntry],
        now: Date
    ) -> [String: CachedAuthorEntry] {
        let live = entries.filter { key, entry in
            isAllowedCacheEntry(key: key, entry: entry, now: now)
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

    private func saveCache(_ entries: [String: CachedAuthorEntry]) {
        do {
            try FileManager.default.createDirectory(
                at: cacheDirectory,
                withIntermediateDirectories: true
            )
            let envelope = DiskCacheEnvelope(schemaVersion: Self.currentSchemaVersion, entries: entries)
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: v3FileURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to save AuthorDirectory v3 cache: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Merge & Compatibility Helpers

    private func mergePersonalProfile(
        cached: AuthorEntityProfile,
        seed: AuthorEntityProfile,
        domain: String
    ) -> AuthorEntityProfile {
        AuthorEntityProfile(
            authorID: cached.authorID ?? seed.authorID,
            domain: domain,
            displayName: cached.displayName.isEmpty ? seed.displayName : cached.displayName,
            isPersonalSite: seed.isPersonalSite,
            avatarURL: cached.avatarURL ?? seed.avatarURL,
            feedURL: cached.feedURL ?? seed.feedURL,
            bio: cached.bio ?? seed.bio,
            sameAs: cached.sameAs.isEmpty ? seed.sameAs : cached.sameAs,
            articles: cached.articles.isEmpty ? seed.articles : cached.articles,
            articleCount: cached.articleCount ?? seed.articleCount,
            enrichmentStatus: cached.enrichmentStatus ?? seed.enrichmentStatus,
            enrichmentLayer: cached.enrichmentLayer ?? seed.enrichmentLayer,
            staleWhileRevalidate: cached.staleWhileRevalidate,
            cachedAt: cached.cachedAt ?? seed.cachedAt,
            identityConflict: cached.identityConflict,
            hasMore: cached.hasMore ?? seed.hasMore,
            nextCursor: cached.nextCursor ?? seed.nextCursor,
            contentKinds: cached.contentKinds ?? seed.contentKinds,
            sourceDomains: cached.sourceDomains ?? seed.sourceDomains,
            bibliographyExhausted: cached.bibliographyExhausted ?? seed.bibliographyExhausted
        )
    }

    private static func mergeWriterProfile(
        incoming: AuthorEntityProfile,
        existing: AuthorEntityProfile?,
        effectiveAuthorID: String?,
        cleanDomain: String
    ) -> AuthorEntityProfile {
        let resolvedDomain = cleanDomain.isEmpty ? (existing?.domain ?? incoming.domain) : cleanDomain
        let resolvedName = trimmedNonEmpty(incoming.displayName) ?? existing?.displayName ?? resolvedDomain
        let resolvedAvatar = trimmedNonEmpty(incoming.avatarURL) ?? existing?.avatarURL
        let resolvedFeed = trimmedNonEmpty(incoming.feedURL) ?? existing?.feedURL
        let resolvedBio = trimmedNonEmpty(incoming.bio) ?? existing?.bio
        let resolvedSameAs = incoming.sameAs.isEmpty ? (existing?.sameAs ?? []) : incoming.sameAs
        let resolvedArticles = incoming.articles.isEmpty ? (existing?.articles ?? []) : incoming.articles
        let resolvedArticleCount: Int? = {
            if let incomingCount = incoming.articleCount {
                return max(incomingCount, resolvedArticles.count)
            }
            if let existingCount = existing?.articleCount {
                return max(existingCount, resolvedArticles.count)
            }
            return resolvedArticles.isEmpty ? nil : resolvedArticles.count
        }()
        let resolvedStatus = trimmedNonEmpty(incoming.enrichmentStatus) ?? existing?.enrichmentStatus
        let resolvedLayer = trimmedNonEmpty(incoming.enrichmentLayer) ?? existing?.enrichmentLayer
        let resolvedCachedAt = trimmedNonEmpty(incoming.cachedAt) ?? existing?.cachedAt
        let resolvedStale = incoming.enrichmentStatus != nil ? incoming.staleWhileRevalidate : (existing?.staleWhileRevalidate ?? incoming.staleWhileRevalidate)
        let resolvedHasMore = incoming.hasMore ?? existing?.hasMore
        let resolvedNextCursor = incoming.hasMore != nil
            ? trimmedNonEmpty(incoming.nextCursor)
            : (trimmedNonEmpty(incoming.nextCursor) ?? existing?.nextCursor)
        let resolvedContentKinds = mergeDistinctNormalizedKinds(
            existing: existing?.contentKinds,
            incoming: incoming.contentKinds,
            articles: resolvedArticles
        )
        let resolvedSourceDomains = mergeDistinctNormalizedDomains(
            existing: existing?.sourceDomains,
            incoming: incoming.sourceDomains,
            articles: resolvedArticles
        )
        let resolvedBibliographyExhausted = incoming.bibliographyExhausted ?? existing?.bibliographyExhausted

        return AuthorEntityProfile(
            authorID: effectiveAuthorID ?? existing?.authorID,
            domain: resolvedDomain,
            displayName: resolvedName,
            isPersonalSite: incoming.isPersonalSite,
            avatarURL: resolvedAvatar,
            feedURL: resolvedFeed,
            bio: resolvedBio,
            sameAs: resolvedSameAs,
            articles: resolvedArticles,
            articleCount: resolvedArticleCount,
            enrichmentStatus: resolvedStatus,
            enrichmentLayer: resolvedLayer,
            staleWhileRevalidate: resolvedStale,
            cachedAt: resolvedCachedAt,
            identityConflict: incoming.identityConflict,
            hasMore: resolvedHasMore,
            nextCursor: resolvedNextCursor,
            contentKinds: resolvedContentKinds,
            sourceDomains: resolvedSourceDomains,
            bibliographyExhausted: resolvedBibliographyExhausted,
            worksReconcileRevision: incoming.worksReconcileRevision ?? existing?.worksReconcileRevision
        )
    }

    private static func mergeDeduplicatedArticles(
        existing: [AuthorResolvedArticle],
        incoming: [AuthorResolvedArticle]
    ) -> [AuthorResolvedArticle] {
        var merged = existing
        var indexByURLKey: [String: Int] = [:]
        indexByURLKey.reserveCapacity(existing.count + incoming.count)
        for (idx, article) in existing.enumerated() {
            let key = canonicalArticleURLKey(article.url)
            if !key.isEmpty, indexByURLKey[key] == nil {
                indexByURLKey[key] = idx
            }
        }
        for article in incoming {
            let key = canonicalArticleURLKey(article.url)
            if !key.isEmpty, let existingIdx = indexByURLKey[key] {
                let current = merged[existingIdx]
                // Server-authoritative merge: the server's non-empty fields always win over
                // locally cached values, because the server is the authoritative source for
                // kind reclassifications, title corrections, and metadata fixes. Local values
                // survive only where the server has no value (e.g. fields only ever
                // populated client-side). current-first merging would pin authoritative
                // corrections out forever — including article→podcast reclassifications.
                merged[existingIdx] = AuthorResolvedArticle(
                    title: trimmedNonEmpty(article.title) ?? current.title,
                    url: trimmedNonEmpty(article.url) ?? current.url,
                    publishedAt: trimmedNonEmpty(article.publishedAt) ?? trimmedNonEmpty(current.publishedAt),
                    summary: trimmedNonEmpty(article.summary) ?? trimmedNonEmpty(current.summary),
                    sourceName: trimmedNonEmpty(article.sourceName) ?? trimmedNonEmpty(current.sourceName),
                    coverImageURL: trimmedNonEmpty(article.coverImageURL) ?? trimmedNonEmpty(current.coverImageURL),
                    readingTimeMinutes: article.readingTimeMinutes ?? current.readingTimeMinutes,
                    sourceDomain: trimmedNonEmpty(article.sourceDomain) ?? trimmedNonEmpty(current.sourceDomain),
                    contentKind: trimmedNonEmpty(article.contentKind) ?? trimmedNonEmpty(current.contentKind),
                    audioURL: trimmedNonEmpty(article.audioURL) ?? trimmedNonEmpty(current.audioURL)
                )
                continue
            }
            if !key.isEmpty {
                indexByURLKey[key] = merged.count
            }
            merged.append(article)
        }
        return merged
    }

    private static func mergeDistinctNormalizedKinds(
        existing: [String]?,
        incoming: [String]?,
        articles: [AuthorResolvedArticle]
    ) -> [String]? {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in (existing ?? []) + (incoming ?? []) {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !norm.isEmpty && seen.insert(norm).inserted {
                result.append(norm)
            }
        }
        for article in articles {
            let norm = article.normalizedContentKind
            if !norm.isEmpty && seen.insert(norm).inserted {
                result.append(norm)
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func mergeDistinctNormalizedDomains(
        existing: [String]?,
        incoming: [String]?,
        articles: [AuthorResolvedArticle]
    ) -> [String]? {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in (existing ?? []) + (incoming ?? []) {
            let norm = AuthorIdentityMatcher.normalizedDomain(from: raw)
            if !norm.isEmpty && seen.insert(norm).inserted {
                result.append(norm)
            }
        }
        for article in articles {
            let norm = article.resolvedSourceDomain
            if !norm.isEmpty && seen.insert(norm).inserted {
                result.append(norm)
            }
        }
        return result.isEmpty ? nil : result
    }

    /// Returns `true` when `candidate` is compatible with `requested` (empty/domain request, exact
    /// normalized match, or shared first-initial + surname like `"O. Bullough"` vs `"Oliver Bullough"`).
    /// Sanitizes trailing editorial title suffixes (` – <Site>`, ` | Archives`) when comparing so
    /// cached suffixed display names and clean canonical names remain mutually compatible.
    /// Fails closed (`false`) on distinct human names (e.g. `"Oliver Bullough"` vs `"Hannah Wohl"`).
    public static func isAuthorNameCompatible(
        requested: String,
        candidate: String,
        domain: String? = nil
    ) -> Bool {
        let trimmedRequested = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedRequested = AuthorIdentityMatcher.sanitizedDisplayName(trimmedRequested, domain: domain)
        let effectiveRequested = sanitizedRequested.isEmpty ? trimmedRequested : sanitizedRequested
        let requestedNormalized = AuthorIdentityMatcher.normalizedAuthorName(effectiveRequested)
        return isNameCompatibleWithRequested(
            requestedRaw: effectiveRequested,
            requestedNormalized: requestedNormalized,
            candidateDisplayName: candidate,
            domain: domain
        )
    }

    private static func isNameCompatibleWithRequested(
        requestedRaw: String,
        requestedNormalized: String,
        candidateDisplayName: String,
        domain: String? = nil
    ) -> Bool {
        let sanitizedReqRaw = AuthorIdentityMatcher.sanitizedDisplayName(requestedRaw, domain: domain)
        let effectiveReqRaw = sanitizedReqRaw.isEmpty ? requestedRaw : sanitizedReqRaw
        let effectiveReqNormalized = sanitizedReqRaw.isEmpty
            ? requestedNormalized
            : AuthorIdentityMatcher.normalizedAuthorName(sanitizedReqRaw)

        guard !effectiveReqNormalized.isEmpty else { return true }
        if effectiveReqRaw.contains(".") && !effectiveReqRaw.contains(" ") {
            return true
        }
        let sanitizedCandidate = AuthorIdentityMatcher.sanitizedDisplayName(candidateDisplayName, domain: domain)
        let effectiveCandidate = sanitizedCandidate.isEmpty ? candidateDisplayName : sanitizedCandidate
        let candidateNormalized = AuthorIdentityMatcher.normalizedAuthorName(effectiveCandidate)
        guard !candidateNormalized.isEmpty else { return true }
        if effectiveReqNormalized == candidateNormalized {
            return true
        }
        let reqTokens = effectiveReqNormalized.split(separator: " ").map(String.init)
        let candTokens = candidateNormalized.split(separator: " ").map(String.init)
        if reqTokens.count >= 2, candTokens.count >= 2,
           let reqFirst = reqTokens.first?.first,
           let candFirst = candTokens.first?.first,
           let reqLast = reqTokens.last,
           let candLast = candTokens.last,
           reqFirst == candFirst,
           reqLast.count >= 3,
           reqLast == candLast {
            return true
        }
        return false
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Scoped Frame-0 Author Avatar Cache Store (Positive + Negative TTL, Strict Identity Isolation)

public enum AuthorAvatarLookupStatus: Sendable, Equatable {
    case hit(URL)
    case negativeCacheHit
    case miss
}

/// Thread-safe, author-ID and composite-writer-key scoped avatar URL store for Frame-0 rendering
/// across Discover cards, Queue/Inbox rows, Reader header, Discover Writers, Following, and Author Detail screens.
///
/// Isolation & Caching Guarantees (Issue #12):
/// 1. When `authorID` or `domain` is provided, lookup strictly checks `"author_id:<id>"` ->
///    `"writer:<domain>:<normalized_name>"` -> `"id:<itemID>"` and NEVER falls back to an ambiguous
///    bare `"author:<name>"` key (eliminating same-name distinct-author portrait bleed).
/// 2. Positive hits expire after `positiveTTLSeconds` (default 24h).
/// 3. Confirmed-missing portraits are negatively cached for `negativeTTLSeconds` (default 6h) so
///    scrolling or reopening screens never triggers repeated upstream lookups.
/// 4. The v2 schema intentionally discards legacy v1 positives because pre-isolation publisher-logo
///    cache entries cannot be distinguished from verified portraits.
public final class AuthorAvatarCacheStore: Sendable {
    public static let defaultStorageKey = "readerpod.author_avatar_cache.v2"
    private static let legacyStorageKeys = ["readerpod.author_avatar_cache.v1"]
    private static let missingPrefix = "__missing__@"
    private static let positivePrefix = "__ts__@"

    private struct Entry: Sendable, Equatable {
        let urlString: String?
        let storedAt: TimeInterval

        var isMissing: Bool { urlString == nil }
    }

    private let storageKey: String?
    private let maxEntries: Int
    private let positiveTTLSeconds: TimeInterval
    private let negativeTTLSeconds: TimeInterval
    private let cacheLock = OSAllocatedUnfairLock<[String: Entry]?>(initialState: nil)

    public init(
        storageKey: String? = defaultStorageKey,
        maxEntries: Int = 300,
        positiveTTLSeconds: TimeInterval = 24 * 60 * 60,
        negativeTTLSeconds: TimeInterval = 6 * 60 * 60
    ) {
        if storageKey == Self.defaultStorageKey {
            for legacyKey in Self.legacyStorageKeys {
                UserDefaults.standard.removeObject(forKey: legacyKey)
            }
        }
        self.storageKey = storageKey
        self.maxEntries = maxEntries
        self.positiveTTLSeconds = positiveTTLSeconds
        self.negativeTTLSeconds = negativeTTLSeconds
    }

    private static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func encodeEntry(_ entry: Entry) -> String {
        let ts = Int(entry.storedAt)
        if let urlString = entry.urlString {
            return "\(positivePrefix)\(ts)|\(urlString)"
        }
        return "\(missingPrefix)\(ts)"
    }

    private static func decodeEntry(_ raw: String, fallbackNow: TimeInterval) -> Entry? {
        if raw.hasPrefix(missingPrefix) {
            let tsString = String(raw.dropFirst(missingPrefix.count))
            let ts = TimeInterval(tsString) ?? fallbackNow
            return Entry(urlString: nil, storedAt: ts)
        }
        if raw.hasPrefix(positivePrefix) {
            let remainder = raw.dropFirst(positivePrefix.count)
            guard let pipeIdx = remainder.firstIndex(of: "|") else { return nil }
            let ts = TimeInterval(String(remainder[..<pipeIdx])) ?? fallbackNow
            let urlStr = String(remainder[remainder.index(after: pipeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !urlStr.isEmpty else { return nil }
            return Entry(urlString: urlStr, storedAt: ts)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Entry(urlString: trimmed, storedAt: fallbackNow)
    }

    private func isFresh(_ entry: Entry, now: TimeInterval) -> Bool {
        let ttl = entry.isMissing ? negativeTTLSeconds : positiveTTLSeconds
        return (now - entry.storedAt) <= ttl
    }

    private func loadLocked(_ state: inout [String: Entry]?, now: TimeInterval) -> [String: Entry] {
        if let cached = state {
            return cached
        }
        var loaded: [String: Entry] = [:]
        if let storageKey,
           let rawDict = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String] {
            loaded.reserveCapacity(rawDict.count)
            for (k, rawVal) in rawDict {
                if let entry = Self.decodeEntry(rawVal, fallbackNow: now), isFresh(entry, now: now) {
                    loaded[k] = entry
                }
            }
        }
        state = loaded
        return loaded
    }

    private func persistDict(_ dict: [String: Entry]) {
        guard let storageKey else { return }
        var encoded: [String: String] = [:]
        encoded.reserveCapacity(dict.count)
        for (k, entry) in dict {
            encoded[k] = Self.encodeEntry(entry)
        }
        UserDefaults.standard.set(encoded, forKey: storageKey)
    }

    private func pruneLocked(_ dict: inout [String: Entry], now: TimeInterval) {
        dict = dict.filter { isFresh($0.value, now: now) }
        if dict.count > maxEntries {
            let sorted = dict.sorted { lhs, rhs in
                if lhs.value.storedAt != rhs.value.storedAt {
                    return lhs.value.storedAt < rhs.value.storedAt
                }
                return lhs.key < rhs.key
            }
            let excess = dict.count - maxEntries
            for (key, _) in sorted.prefix(excess) {
                dict.removeValue(forKey: key)
            }
        }
    }

    public func store(
        url: URL,
        authorID: String? = nil,
        itemID: String = "",
        authorName: String = "",
        domain: String? = nil,
        now: Date = Date()
    ) {
        let value = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let nowTS = now.timeIntervalSince1970
        let entry = Entry(urlString: value, storedAt: nowTS)

        let updated = cacheLock.withLock { state -> [String: Entry] in
            var dict = loadLocked(&state, now: nowTS)
            let cleanID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(authorName)
            let cleanDomain = domain.map(AuthorIdentityMatcher.normalizedDomain(from:)) ?? ""

            if !cleanID.isEmpty {
                dict["author_id:\(cleanID)"] = entry
            }
            if !cleanDomain.isEmpty, !normAuthor.isEmpty {
                dict["writer:\(cleanDomain):\(normAuthor)"] = entry
            }
            if !itemID.isEmpty {
                dict["id:\(itemID)"] = entry
            }
            // Only populate unscoped bare-name fallback when neither canonical authorID nor domain was supplied.
            if cleanID.isEmpty && cleanDomain.isEmpty {
                let rawNormAuthor = Self.normalizedKey(authorName)
                if !rawNormAuthor.isEmpty && !rawNormAuthor.contains(".") {
                    dict["author:\(rawNormAuthor)"] = entry
                }
                if !normAuthor.isEmpty && !normAuthor.contains(".") {
                    dict["author:\(normAuthor)"] = entry
                }
            }
            pruneLocked(&dict, now: nowTS)
            state = dict
            return dict
        }

        persistDict(updated)
    }

    /// Records a bounded negative-cache tombstone for a writer confirmed to have no verified portrait.
    /// Scoped strictly to `author_id:<id>` and `writer:<domain>:<name>` — never poisons bare names.
    public func recordMissing(
        authorID: String? = nil,
        authorName: String = "",
        domain: String? = nil,
        now: Date = Date()
    ) {
        let nowTS = now.timeIntervalSince1970
        let tombstone = Entry(urlString: nil, storedAt: nowTS)

        let updated = cacheLock.withLock { state -> [String: Entry]? in
            var dict = loadLocked(&state, now: nowTS)
            let cleanID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(authorName)
            let cleanDomain = domain.map(AuthorIdentityMatcher.normalizedDomain(from:)) ?? ""
            var wrote = false

            if !cleanID.isEmpty {
                dict["author_id:\(cleanID)"] = tombstone
                wrote = true
            }
            if !cleanDomain.isEmpty, !normAuthor.isEmpty {
                dict["writer:\(cleanDomain):\(normAuthor)"] = tombstone
                wrote = true
            }
            guard wrote else { return nil }
            pruneLocked(&dict, now: nowTS)
            state = dict
            return dict
        }

        if let updated {
            persistDict(updated)
        }
    }

    public func invalidate(
        authorID: String? = nil,
        authorName: String = "",
        domain: String? = nil,
        itemID: String = ""
    ) {
        let nowTS = Date().timeIntervalSince1970
        let updated = cacheLock.withLock { state -> [String: Entry] in
            var dict = loadLocked(&state, now: nowTS)
            if let rawID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
                dict.removeValue(forKey: "author_id:\(rawID.lowercased())")
            }
            let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(authorName)
            let cleanDomain = domain.map(AuthorIdentityMatcher.normalizedDomain(from:)) ?? ""
            if !cleanDomain.isEmpty, !normAuthor.isEmpty {
                dict.removeValue(forKey: "writer:\(cleanDomain):\(normAuthor)")
            }
            if !itemID.isEmpty {
                dict.removeValue(forKey: "id:\(itemID)")
            }
            state = dict
            return dict
        }
        persistDict(updated)
    }

    public func status(
        authorID: String? = nil,
        itemID: String = "",
        authorName: String = "",
        domain: String? = nil,
        now: Date = Date()
    ) -> AuthorAvatarLookupStatus {
        let nowTS = now.timeIntervalSince1970
        let dict = cacheLock.withLock { state in
            loadLocked(&state, now: nowTS)
        }

        let cleanID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normAuthor = AuthorIdentityMatcher.normalizedAuthorName(authorName)
        let cleanDomain = domain.map(AuthorIdentityMatcher.normalizedDomain(from:)) ?? ""

        var scopedCandidates: [String] = []
        if !cleanID.isEmpty {
            scopedCandidates.append("author_id:\(cleanID)")
        }
        if !cleanDomain.isEmpty, !normAuthor.isEmpty {
            scopedCandidates.append("writer:\(cleanDomain):\(normAuthor)")
        }
        if !itemID.isEmpty {
            scopedCandidates.append("id:\(itemID)")
        }

        var sawFreshNegative = false
        for key in scopedCandidates {
            guard let entry = dict[key], isFresh(entry, now: nowTS) else { continue }
            if let raw = entry.urlString, let url = URL(string: raw) {
                return .hit(url)
            }
            sawFreshNegative = true
        }
        if sawFreshNegative {
            return .negativeCacheHit
        }

        // Strict same-name isolation: NEVER consult unscoped bare `author:<name>` when caller supplied authorID or domain.
        if cleanID.isEmpty && cleanDomain.isEmpty {
            var bareCandidates: [String] = []
            let rawNormAuthor = Self.normalizedKey(authorName)
            if !rawNormAuthor.isEmpty && !rawNormAuthor.contains(".") {
                bareCandidates.append("author:\(rawNormAuthor)")
            }
            if !normAuthor.isEmpty && !normAuthor.contains(".") && normAuthor != rawNormAuthor {
                bareCandidates.append("author:\(normAuthor)")
            }
            for key in bareCandidates {
                guard let entry = dict[key], isFresh(entry, now: nowTS) else { continue }
                if let raw = entry.urlString, let url = URL(string: raw) {
                    return .hit(url)
                }
            }
        }

        return .miss
    }

    public func url(
        authorID: String? = nil,
        itemID: String = "",
        authorName: String = "",
        domain: String? = nil,
        now: Date = Date()
    ) -> URL? {
        if case .hit(let resolvedURL) = status(
            authorID: authorID,
            itemID: itemID,
            authorName: authorName,
            domain: domain,
            now: now
        ) {
            return resolvedURL
        }
        return nil
    }

    public func clear() {
        cacheLock.withLock { state in
            state = [:]
        }
        if let storageKey {
            UserDefaults.standard.removeObject(forKey: storageKey)
        }
    }
}


import Foundation
import os

// MARK: - Bounded Read-Only Author Registry Batch Wire Contract (`POST /v1/authors/batch`)

public struct AuthorBatchLookupItem: Sendable, Equatable, Hashable, Encodable {
    public let key: String
    public let authorID: String?
    public let domain: String
    public let authorName: String
    public let handle: String?

    enum CodingKeys: String, CodingKey {
        case key
        case authorID = "author_id"
        case domain
        case authorName = "author_name"
        case handle
    }

    public init(
        key: String? = nil,
        authorID: String? = nil,
        domain: String,
        authorName: String,
        handle: String? = nil
    ) {
        let cleanDomain = AuthorIdentityMatcher.normalizedDomain(from: domain)
        let cleanName = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveID = (cleanID?.isEmpty == false) ? cleanID : nil
        let cleanHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHandle = (cleanHandle?.isEmpty == false) ? cleanHandle : nil

        self.authorID = effectiveID
        self.domain = cleanDomain
        self.authorName = cleanName
        self.handle = effectiveHandle
        if let explicitKey = key?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitKey.isEmpty {
            self.key = explicitKey
        } else if let effectiveID {
            self.key = effectiveID
        } else {
            self.key = "\(cleanDomain)::\(AuthorIdentityMatcher.authorKeySlug(from: cleanName))"
        }
    }

    /// Canonical deduplication key isolating distinct writers even on the same multi-author domain.
    public var canonicalDedupKey: String {
        if let authorID, !authorID.isEmpty {
            return "id:\(authorID)"
        }
        return "writer:\(domain)::\(AuthorIdentityMatcher.normalizedAuthorName(authorName))"
    }
}

public struct AuthorBatchLookupRequestDTO: Sendable, Encodable {
    public let authors: [AuthorBatchLookupItem]

    public init(authors: [AuthorBatchLookupItem]) {
        self.authors = authors
    }
}

public struct AuthorBatchLookupResultDTO: Sendable, Equatable, Decodable {
    public let key: String
    public let authorID: String?
    public let found: Bool
    public let domain: String
    public let displayName: String?
    public let isPersonalSite: Bool
    public let avatarURL: String?
    public let avatarSource: String
    public let feedURL: String?
    public let staleWhileRevalidate: Bool
    public let cachedAt: String?

    enum CodingKeys: String, CodingKey {
        case key
        case authorID = "author_id"
        case found
        case domain
        case displayName = "display_name"
        case isPersonalSite = "is_personal_site"
        case avatarURL = "avatar_url"
        case avatarSource = "avatar_source"
        case feedURL = "feed_url"
        case staleWhileRevalidate = "stale_while_revalidate"
        case cachedAt = "cached_at"
    }

    public init(
        key: String,
        authorID: String? = nil,
        found: Bool,
        domain: String,
        displayName: String? = nil,
        isPersonalSite: Bool = false,
        avatarURL: String? = nil,
        avatarSource: String = "none",
        feedURL: String? = nil,
        staleWhileRevalidate: Bool = false,
        cachedAt: String? = nil
    ) {
        self.key = key
        self.authorID = authorID
        self.found = found
        self.domain = domain
        self.displayName = displayName
        self.isPersonalSite = isPersonalSite
        self.avatarURL = avatarURL
        self.avatarSource = avatarSource
        self.feedURL = feedURL
        self.staleWhileRevalidate = staleWhileRevalidate
        self.cachedAt = cachedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        authorID = try container.decodeIfPresent(String.self, forKey: .authorID)
        found = try container.decodeIfPresent(Bool.self, forKey: .found) ?? false
        domain = try container.decodeIfPresent(String.self, forKey: .domain) ?? ""
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        isPersonalSite = try container.decodeIfPresent(Bool.self, forKey: .isPersonalSite) ?? false
        avatarURL = try container.decodeIfPresent(String.self, forKey: .avatarURL)
        avatarSource = try container.decodeIfPresent(String.self, forKey: .avatarSource) ?? "none"
        feedURL = try container.decodeIfPresent(String.self, forKey: .feedURL)
        staleWhileRevalidate = try container.decodeIfPresent(Bool.self, forKey: .staleWhileRevalidate) ?? false
        cachedAt = try container.decodeIfPresent(String.self, forKey: .cachedAt)
    }

    public var verifiedAvatarURL: URL? {
        let normalizedSource = avatarSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedSource != "multi_author_publication", normalizedSource != "none" else {
            return nil
        }
        guard let raw = avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }
}

public struct AuthorBatchLookupResponseDTO: Sendable, Equatable, Decodable {
    public let results: [AuthorBatchLookupResultDTO]
    public let checkedCount: Int
    public let hitCount: Int
    public let readOnly: Bool

    enum CodingKeys: String, CodingKey {
        case results
        case checkedCount = "checked_count"
        case hitCount = "hit_count"
        case readOnly = "read_only"
    }

    public init(
        results: [AuthorBatchLookupResultDTO],
        checkedCount: Int? = nil,
        hitCount: Int? = nil,
        readOnly: Bool = true
    ) {
        self.results = results
        self.checkedCount = checkedCount ?? results.count
        self.hitCount = hitCount ?? results.filter(\.found).count
        self.readOnly = readOnly
    }
}

// MARK: - Bounded Request-Deduplicating Batch Hydration Coordinator

/// Coordinates bounded, deduplicated, negative-cache-aware batch hydration of writer avatars
/// against Edge `POST /v1/authors/batch` (strictly read-only R2 lookups, zero scroll-time storms).
public final class AuthorBatchHydrationCoordinator: Sendable {
    public static let defaultMaxBatchSize = 25

    private let maxBatchSize: Int
    private let inFlightLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    public init(maxBatchSize: Int = defaultMaxBatchSize) {
        self.maxBatchSize = max(1, min(30, maxBatchSize))
    }

    /// Plans bounded chunks for candidates that are neither cached (positive or negative) nor already in-flight.
    /// Marks planned keys as in-flight immediately; callers MUST invoke `finish(keys:)` in `defer`.
    public func claimBatches(
        for candidates: [AuthorBatchLookupItem],
        avatarStore: AuthorAvatarCacheStore,
        now: Date = Date()
    ) -> (batches: [[AuthorBatchLookupItem]], claimedKeys: Set<String>) {
        guard !candidates.isEmpty else { return ([], []) }

        var uniquePending: [AuthorBatchLookupItem] = []
        var seenLocal: Set<String> = []

        for item in candidates {
            guard !item.domain.isEmpty || (item.authorID?.isEmpty == false) else { continue }
            guard !item.authorName.isEmpty || (item.authorID?.isEmpty == false) else { continue }
            let dedupKey = item.canonicalDedupKey
            guard seenLocal.insert(dedupKey).inserted else { continue }

            let cacheStatus = avatarStore.status(
                authorID: item.authorID,
                itemID: "",
                authorName: item.authorName,
                domain: item.domain,
                now: now
            )
            switch cacheStatus {
            case .hit, .negativeCacheHit:
                continue
            case .miss:
                uniquePending.append(item)
            }
        }

        guard !uniquePending.isEmpty else { return ([], []) }

        let pendingSnapshot = uniquePending
        let claimed: [AuthorBatchLookupItem] = inFlightLock.withLock { inFlight in
            var newlyClaimed: [AuthorBatchLookupItem] = []
            for item in pendingSnapshot {
                let dedupKey = item.canonicalDedupKey
                if inFlight.insert(dedupKey).inserted {
                    newlyClaimed.append(item)
                }
            }
            return newlyClaimed
        }

        guard !claimed.isEmpty else { return ([], []) }

        var chunks: [[AuthorBatchLookupItem]] = []
        var start = 0
        while start < claimed.count {
            let end = min(start + maxBatchSize, claimed.count)
            chunks.append(Array(claimed[start..<end]))
            start = end
        }
        return (chunks, Set(claimed.map(\.canonicalDedupKey)))
    }

    public func finish(keys: Set<String>) {
        guard !keys.isEmpty else { return }
        inFlightLock.withLock { inFlight in
            inFlight.subtract(keys)
        }
    }

    public func inFlightCount() -> Int {
        inFlightLock.withLock { $0.count }
    }

    /// Applies a `POST /v1/authors/batch` response into `avatarStore` (positive hits + negative tombstones)
    /// and optional `registryStore`. Returns the count of newly stored verified portraits.
    @discardableResult
    public func apply(
        response: AuthorBatchLookupResponseDTO,
        requestedItems: [AuthorBatchLookupItem],
        avatarStore: AuthorAvatarCacheStore,
        registryStore: AuthorRegistryCacheStore? = nil,
        now: Date = Date()
    ) -> Int {
        let requestedByKey = Dictionary(uniqueKeysWithValues: requestedItems.map { ($0.key, $0) })
        var hydratedCount = 0
        var handledKeys: Set<String> = []

        for result in response.results {
            handledKeys.insert(result.key)
            let req = requestedByKey[result.key]
            let effectiveID = result.authorID ?? req?.authorID
            let effectiveName = req?.authorName ?? result.displayName ?? ""
            let effectiveDomain = (req?.domain.isEmpty == false ? req?.domain : nil) ?? result.domain

            if let verifiedURL = result.verifiedAvatarURL {
                avatarStore.store(
                    url: verifiedURL,
                    authorID: effectiveID,
                    itemID: "",
                    authorName: effectiveName,
                    domain: effectiveDomain,
                    now: now
                )
                registryStore?.hydrateFrameZeroAuthor(
                    authorID: effectiveID,
                    authorName: effectiveName.isEmpty ? result.displayName : effectiveName,
                    domain: effectiveDomain,
                    avatarURL: verifiedURL.absoluteString,
                    now: now
                )
                hydratedCount += 1
            } else {
                avatarStore.recordMissing(
                    authorID: effectiveID,
                    authorName: effectiveName,
                    domain: effectiveDomain,
                    now: now
                )
            }
        }

        // Negatively cache any requested items omitted from the response so they don't re-query on scroll.
        for item in requestedItems where !handledKeys.contains(item.key) {
            avatarStore.recordMissing(
                authorID: item.authorID,
                authorName: item.authorName,
                domain: item.domain,
                now: now
            )
        }

        return hydratedCount
    }
}

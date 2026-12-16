import Foundation
import OSLog
import ReaderPodCore

// MARK: - Author Directory (Author Registry V2 Client)

@MainActor
public enum AuthorDirectory {
    private nonisolated static let logger = Logger(subsystem: "app.readerpod.ios", category: "AuthorDirectory")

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
                feedURL: "https://feeds.feedburner.com/PaulGrahamEssays"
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
                domain: "slatestarcodex.com",
                displayName: "Scott Alexander",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/slatestarcodex",
                feedURL: "https://slatestarcodex.com/feed/"
            ),
            AuthorEntityProfile(
                domain: "rootsofprogress.org",
                displayName: "The Roots of Progress",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://rootsofprogress.org/feed.xml"
            ),
            AuthorEntityProfile(
                domain: "afterbabel.com",
                displayName: "After Babel",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://www.afterbabel.com/feed"
            ),
            AuthorEntityProfile(
                domain: "lesswrong.com",
                displayName: "LessWrong",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://www.lesswrong.com/feed.xml"
            ),
            AuthorEntityProfile(
                domain: "wired.com",
                displayName: "WIRED",
                isPersonalSite: false,
                avatarURL: nil,
                feedURL: "https://www.wired.com/feed/rss"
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

    private nonisolated static let cacheDirectoryURL: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ReaderPod", isDirectory: true)
    }()

    /// Schema-v3 (`author_directory_v3.json`) isolated store backed by `ReaderPodCore`.
    /// Migrates valid entries from `author_directory_v2.json` on first load while explicitly
    /// purging any poisoned bare-domain entry where `isPersonalSite == false`.
    private nonisolated static let cacheStore = AuthorRegistryCacheStore(
        cacheDirectory: cacheDirectoryURL,
        curatedSeeds: curatedSeeds,
        migrateLegacyDefaults: true
    )

    private nonisolated static let batchHydrationCoordinator = AuthorBatchHydrationCoordinator(
        maxBatchSize: AuthorBatchHydrationCoordinator.defaultMaxBatchSize
    )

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

    // MARK: - Strict MainActor Directory Lookups & Persistence

    /// Bare-domain lookup — ONLY returns verified personal sites (`isPersonalSite == true`)
    /// or curated personal-site seeds. NEVER returns a multi-author writer record.
    public static func profile(forDomain rawDomain: String) -> AuthorEntityProfile? {
        cacheStore.profile(forDomain: rawDomain)
    }

    /// Strict canonical Author Registry V2 lookup:
    /// `authorID` (`id:<author_id>`) -> composite writer key (`writer:<domain>:<normalized_author_name>`)
    /// -> exact `displayName` match -> personal-site bare domain ONLY when `authorName` is empty
    /// or matches the site domain AND `entry.isPersonalSite == true`.
    public static func profile(
        forAuthorID authorID: String? = nil,
        authorName: String? = nil,
        domain rawDomain: String? = nil
    ) -> AuthorEntityProfile? {
        cacheStore.profile(forAuthorID: authorID, authorName: authorName, domain: rawDomain)
    }

    public static func profile(forAuthorName name: String, domain rawDomain: String? = nil) -> AuthorEntityProfile? {
        profile(forAuthorID: nil, authorName: name, domain: rawDomain)
    }

    public static func recordWriterProfile(
        domain: String,
        authorName: String,
        authorID: String? = nil,
        profile: AuthorEntityProfile
    ) {
        cacheStore.recordWriterProfile(
            domain: domain,
            authorName: authorName,
            authorID: authorID,
            profile: profile
        )
    }

    /// Records a verified personal-site profile under its bare domain key.
    /// HARD GUARD: `guard isPersonalSite else { return }` — individual contributors on
    /// multi-author publications MUST use `recordWriterProfile(...)`.
    public static func recordDiscovered(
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
        bibliographyExhausted: Bool? = nil
    ) {
        guard isPersonalSite else { return }
        cacheStore.recordDiscovered(
            domain: domain,
            displayName: displayName,
            avatarURL: avatarURL,
            feedURL: feedURL,
            isPersonalSite: true,
            articles: articles,
            authorID: authorID,
            bio: bio,
            sameAs: sameAs,
            articleCount: articleCount,
            enrichmentStatus: enrichmentStatus,
            enrichmentLayer: enrichmentLayer,
            staleWhileRevalidate: staleWhileRevalidate,
            cachedAt: cachedAt,
            identityConflict: identityConflict,
            hasMore: hasMore,
            nextCursor: nextCursor,
            contentKinds: contentKinds,
            sourceDomains: sourceDomains,
            bibliographyExhausted: bibliographyExhausted
        )
    }

    /// Immediately hydrates both `AuthorDirectory` (keyed by `authorID` / `writer:` key) and
    /// `AuthorAvatarCache` for Frame-0 avatar display on Discover cards and Article headers.
    public static func hydrateFrameZeroAuthor(
        authorID: String?,
        authorName: String?,
        domain: String?,
        avatarURL: String?,
        itemID: String = ""
    ) {
        cacheStore.hydrateFrameZeroAuthor(
            authorID: authorID,
            authorName: authorName,
            domain: domain,
            avatarURL: avatarURL
        )
        if let rawAvatar = avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawAvatar.isEmpty,
           let parsedURL = URL(string: rawAvatar),
           let scheme = parsedURL.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            AuthorAvatarCache.store(
                url: parsedURL,
                authorID: authorID,
                itemID: itemID,
                authorName: authorName ?? "",
                domain: domain
            )
        }
    }

    /// Batch Frame-0 hydration when Discover feed or related cards arrive.
    public static func hydrateDiscoverCards(_ cards: [DiscoverCardItem]) {
        for card in cards {
            guard card.primaryAuthorID != nil || card.authorAvatarURL != nil else { continue }
            hydrateFrameZeroAuthor(
                authorID: card.primaryAuthorID,
                authorName: card.primaryAuthor,
                domain: card.sourceDomain,
                avatarURL: card.authorAvatarURL,
                itemID: card.articleID
            )
        }
    }

    /// Bounded, read-only R2 batch hydration (`POST /v1/authors/batch`, <= 25 writers/request)
    /// for Discover Writers, Writer Categories, Search, and Following lists.
    ///
    /// Guarantees:
    /// - Zero network calls for writers already present in positive or negative TTL cache.
    /// - Concurrent calls deduplicate in-flight keys automatically.
    /// - Zero upstream scrapes or paid Firecrawl calls (Edge endpoint is strictly R2 read-only).
    @discardableResult
    public static func hydrateWritersBatch(_ items: [AuthorBatchLookupItem]) async -> Int {
        let claim = batchHydrationCoordinator.claimBatches(
            for: items,
            avatarStore: AuthorAvatarCache.sharedStore
        )
        guard !claim.batches.isEmpty else { return 0 }
        defer { batchHydrationCoordinator.finish(keys: claim.claimedKeys) }

        let timer = ReliabilityOperationTimer()
        let endpoint = LiveServicesManager.apiBaseURL
            .appendingPathComponent("authors")
            .appendingPathComponent("batch")

        var totalHydrated = 0
        var hadNetworkFailure = false
        for batch in claim.batches {
            guard !Task.isCancelled else { break }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 8
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let body = try? JSONEncoder().encode(AuthorBatchLookupRequestDTO(authors: batch)) else {
                continue
            }
            request.httpBody = body

            do {
                let signed = try await LiveServicesManager.authorizedProductRequest(request)
            let (data, response) = try await ResilientHTTPClient.shared.data(for: signed)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    hadNetworkFailure = true
                    continue
                }
                let decoded = try JSONDecoder().decode(AuthorBatchLookupResponseDTO.self, from: data)
                let hydrated = batchHydrationCoordinator.apply(
                    response: decoded,
                    requestedItems: batch,
                    avatarStore: AuthorAvatarCache.sharedStore,
                    registryStore: cacheStore
                )
                totalHydrated += hydrated
            } catch {
                hadNetworkFailure = true
                logger.debug("Read-only author batch hydration skipped: \(error.localizedDescription, privacy: .public)")
            }
        }

        if totalHydrated > 0 {
            AuthorAvatarRegistryObserver.shared.notifyUpdated()
        }

        LiveServicesManager.reliabilityTelemetry.recordAuthorAvatarResolved(
            operationID: timer.operationID,
            resolutionSource: totalHydrated > 0 ? .verifiedPortrait : (hadNetworkFailure ? .none : .monogramFallback),
            result: totalHydrated > 0 ? .success : (hadNetworkFailure ? .failure : .fallback),
            cacheHit: totalHydrated > 0 ? .network : .none,
            durationMS: timer.elapsedMilliseconds(),
            networkState: hadNetworkFailure ? .unknown : .online
        )
        return totalHydrated
    }

    public static func clearCache() {
        cacheStore.clearCache()
    }

    // MARK: - Fast O(1) Author Registry Read (`GET /v1/authors/{author_id}`)

    public static func fetchProfile(
        authorID rawAuthorID: String,
        fallbackDomain: String? = nil,
        fallbackAuthorName: String? = nil,
        refresh: Bool = false
    ) async -> AuthorEntityProfile? {
        let trimmedID = rawAuthorID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }

        let endpointBase = LiveServicesManager.apiBaseURL
            .appendingPathComponent("authors")
            .appendingPathComponent(trimmedID)
        var components = URLComponents(url: endpointBase, resolvingAgainstBaseURL: false)
        if refresh {
            components?.queryItems = [URLQueryItem(name: "refresh", value: "1")]
        }
        guard let endpoint = components?.url else {
            return profile(forAuthorID: trimmedID, authorName: fallbackAuthorName, domain: fallbackDomain)
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let signed = try await LiveServicesManager.authorizedProductRequest(request)
            let (data, response) = try await ResilientHTTPClient.shared.data(for: signed)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(AuthorResolveResponseDTO.self, from: data)
            let normFallbackDomain = normalizedDomain(from: fallbackDomain ?? "")
            let effectiveFallbackName = fallbackAuthorName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? normFallbackDomain
            return persistResolvedDTO(
                decoded,
                requestedDomain: normFallbackDomain,
                requestedAuthorHint: fallbackAuthorName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                fallbackAuthorLabel: effectiveFallbackName,
                fallbackAuthorID: trimmedID
            )
        } catch {
            logger.debug("Fast author registry read failed for id=\(trimmedID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Paginated Author Works (`GET /v1/authors/{author_id}/articles`)

    /// Fetches a cursor-paginated page of works for `authorID` (optionally filtered by `kind`:
    /// `"all" | "article" | "podcast"`) and persists appended articles into the local v3 cache so
    /// returning to this author renders all already-loaded pages immediately.
    public static func fetchArticlesPage(
        authorID rawAuthorID: String,
        cursor: String? = nil,
        limit: Int = 20,
        kind: String = "all",
        fallbackDomain: String? = nil,
        fallbackAuthorName: String? = nil
    ) async -> AuthorArticlesPageResponseDTO? {
        let trimmedID = rawAuthorID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return nil }

        let clampedLimit = max(1, min(50, limit))
        let normalizedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveKind = normalizedKind.isEmpty ? "all" : normalizedKind

        let endpointBase = LiveServicesManager.apiBaseURL
            .appendingPathComponent("authors")
            .appendingPathComponent(trimmedID)
            .appendingPathComponent("articles")
        var components = URLComponents(url: endpointBase, resolvingAgainstBaseURL: false)
        var queryItems: [URLQueryItem] = []
        if let cleanCursor = cursor?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanCursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cleanCursor))
        }
        queryItems.append(URLQueryItem(name: "limit", value: String(clampedLimit)))
        queryItems.append(URLQueryItem(name: "kind", value: effectiveKind))
        components?.queryItems = queryItems
        guard let endpoint = components?.url else { return nil }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 18
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let signed = try await LiveServicesManager.authorizedProductRequest(request)
            let (data, response) = try await ResilientHTTPClient.shared.data(for: signed)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                logger.warning("Author articles page HTTP \(status) for id=\(trimmedID, privacy: .public)")
                return nil
            }
            let decoded = try JSONDecoder().decode(AuthorArticlesPageResponseDTO.self, from: data)
            cacheStore.appendPaginatedArticles(
                authorID: decoded.authorID.isEmpty ? trimmedID : decoded.authorID,
                domain: fallbackDomain,
                authorName: fallbackAuthorName,
                page: decoded,
                updatePaginationCursor: effectiveKind == "all"
            )
            return decoded
        } catch {
            logger.debug("Author articles page fetch failed for id=\(trimmedID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Remote Resolution (`GET /v1/authors/resolve`)

    public static func resolveRemote(
        domain rawDomain: String,
        sampleTitle: String? = nil,
        authorID: String? = nil,
        xHandle: String? = nil,
        articleURL: String? = nil,
        refresh: Bool = false
    ) async -> AuthorEntityProfile? {
        let normalized = normalizedDomain(from: rawDomain)
        let isXAuthor = AuthorIdentityMatcher.isXHost(normalized)
        let isSharedHost = AuthorIdentityMatcher.isSharedHostingDomain(normalized)
        let cleanedAuthorHint = sampleTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedHandle = AuthorIdentityMatcher.sanitizeXHandle(xHandle)
            ?? articleURL.flatMap(AuthorIdentityMatcher.extractXHandle(from:))

        // 1. O(1) Author Registry read by canonical author_id when available
        if let cleanedAuthorID,
           let byID = await fetchProfile(
               authorID: cleanedAuthorID,
               fallbackDomain: normalized,
               fallbackAuthorName: cleanedAuthorHint,
               refresh: refresh
           ) {
            if let cleanedAuthorHint,
               !AuthorRegistryCacheStore.isAuthorNameCompatible(requested: cleanedAuthorHint, candidate: byID.displayName) {
                // Fail-closed: if the ID returned a conflicting name, fall through to explicit domain+author resolve.
                logger.warning("Author ID \(cleanedAuthorID, privacy: .public) name mismatch; falling back to /v1/authors/resolve")
            } else {
                return byID
            }
        }

        guard !normalized.isEmpty else {
            return profile(forAuthorID: cleanedAuthorID, authorName: cleanedAuthorHint, domain: nil)
        }
        if isSharedHost && !isXAuthor && cleanedAuthorHint == nil {
            return nil
        }
        if isXAuthor, cleanedAuthorHint == nil, cleanedHandle == nil {
            return nil
        }

        let authorLabel = cleanedAuthorHint ?? cleanedHandle ?? normalized

        var components = URLComponents(
            url: LiveServicesManager.apiBaseURL
                .appendingPathComponent("authors")
                .appendingPathComponent("resolve"),
            resolvingAgainstBaseURL: false
        )
        var queryItems = [URLQueryItem(name: "domain", value: normalized)]
        if let cleanedAuthorHint {
            queryItems.append(URLQueryItem(name: "author", value: cleanedAuthorHint))
        }
        if let cleanedAuthorID {
            queryItems.append(URLQueryItem(name: "author_id", value: cleanedAuthorID))
        }
        if let cleanedHandle {
            queryItems.append(URLQueryItem(name: "handle", value: cleanedHandle))
        }
        if let cleanedURL = articleURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            queryItems.append(URLQueryItem(name: "url", value: cleanedURL))
        }
        if refresh {
            queryItems.append(URLQueryItem(name: "refresh", value: "1"))
        }
        components?.queryItems = queryItems
        guard let endpoint = components?.url else {
            return profile(forAuthorID: cleanedAuthorID, authorName: cleanedAuthorHint, domain: normalized)
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 18
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let signed = try await LiveServicesManager.authorizedProductRequest(request)
            let (data, response) = try await ResilientHTTPClient.shared.data(for: signed)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                logger.warning("Remote author resolve returned HTTP \(status) for \(normalized, privacy: .public)")
                LiveServicesManager.trackAuthorFeedLoadFailed(
                    domain: normalized,
                    author: authorLabel,
                    reason: "author_resolve_http_error",
                    httpStatus: status >= 0 ? status : nil
                )
                return profile(forAuthorID: cleanedAuthorID, authorName: cleanedAuthorHint, domain: normalized)
            }

            let decoded = try JSONDecoder().decode(AuthorResolveResponseDTO.self, from: data)
            return persistResolvedDTO(
                decoded,
                requestedDomain: normalized,
                requestedAuthorHint: cleanedAuthorHint,
                fallbackAuthorLabel: authorLabel,
                fallbackAuthorID: cleanedAuthorID
            )
        } catch {
            logger.warning("Remote author resolve failed for \(normalized, privacy: .public): \(error.localizedDescription, privacy: .public)")
            LiveServicesManager.trackAuthorFeedLoadFailed(
                domain: normalized,
                author: authorLabel,
                reason: "author_resolve_\(ReliabilityErrorCategory.classify(error).rawValue)"
            )
            return profile(forAuthorID: cleanedAuthorID, authorName: cleanedAuthorHint, domain: normalized)
        }
    }

    // MARK: - DTO Persistence & Avatar Hydration

    private static func persistResolvedDTO(
        _ decoded: AuthorResolveResponseDTO,
        requestedDomain: String,
        requestedAuthorHint: String?,
        fallbackAuthorLabel: String,
        fallbackAuthorID: String?
    ) -> AuthorEntityProfile {
        let isXAuthor = AuthorIdentityMatcher.isXHost(requestedDomain)
        var entityProfile = decoded.toEntityProfile(
            fallbackDomain: requestedDomain,
            fallbackAuthorName: fallbackAuthorLabel,
            isXHost: isXAuthor
        )
        if entityProfile.authorID == nil, let fallbackAuthorID {
            entityProfile = AuthorEntityProfile(
                authorID: fallbackAuthorID,
                domain: entityProfile.domain,
                displayName: entityProfile.displayName,
                isPersonalSite: entityProfile.isPersonalSite,
                avatarURL: entityProfile.avatarURL,
                feedURL: entityProfile.feedURL,
                bio: entityProfile.bio,
                sameAs: entityProfile.sameAs,
                articles: entityProfile.articles,
                articleCount: entityProfile.articleCount,
                enrichmentStatus: entityProfile.enrichmentStatus,
                enrichmentLayer: entityProfile.enrichmentLayer,
                staleWhileRevalidate: entityProfile.staleWhileRevalidate,
                cachedAt: entityProfile.cachedAt,
                identityConflict: entityProfile.identityConflict,
                hasMore: entityProfile.hasMore,
                nextCursor: entityProfile.nextCursor,
                contentKinds: entityProfile.contentKinds,
                sourceDomains: entityProfile.sourceDomains,
                bibliographyExhausted: entityProfile.bibliographyExhausted
            )
        }

        let effectiveDomain = entityProfile.domain
        let isWriterDistinctFromDomain = (requestedAuthorHint != nil)
            && !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: requestedAuthorHint!, domain: effectiveDomain)

        let allowBareDomainWrite = entityProfile.isPersonalSite
            && !isXAuthor
            && !isWriterDistinctFromDomain
            && !isSharedHostingDomain(effectiveDomain)
            && (curatedSeeds[effectiveDomain]?.isPersonalSite ?? true)

        if allowBareDomainWrite {
            recordDiscovered(
                domain: effectiveDomain,
                displayName: entityProfile.displayName,
                avatarURL: entityProfile.avatarURL,
                feedURL: entityProfile.feedURL,
                isPersonalSite: true,
                articles: entityProfile.articles,
                authorID: entityProfile.authorID,
                bio: entityProfile.bio,
                sameAs: entityProfile.sameAs,
                articleCount: entityProfile.articleCount,
                enrichmentStatus: entityProfile.enrichmentStatus,
                enrichmentLayer: entityProfile.enrichmentLayer,
                staleWhileRevalidate: entityProfile.staleWhileRevalidate,
                cachedAt: entityProfile.cachedAt,
                identityConflict: entityProfile.identityConflict,
                hasMore: entityProfile.hasMore,
                nextCursor: entityProfile.nextCursor,
                contentKinds: entityProfile.contentKinds,
                sourceDomains: entityProfile.sourceDomains,
                bibliographyExhausted: entityProfile.bibliographyExhausted
            )
        } else {
            recordWriterProfile(
                domain: effectiveDomain,
                authorName: entityProfile.displayName,
                authorID: entityProfile.authorID,
                profile: entityProfile
            )
            // Also index under the requested domain + requested hint when they refer to the same writer
            // (e.g. writer's canonical profile domain differs from the publication domain where the article was read).
            if let requestedAuthorHint,
               !requestedDomain.isEmpty,
               AuthorRegistryCacheStore.isAuthorNameCompatible(requested: requestedAuthorHint, candidate: entityProfile.displayName),
               (requestedDomain != effectiveDomain || requestedAuthorHint.caseInsensitiveCompare(entityProfile.displayName) != .orderedSame) {
                recordWriterProfile(
                    domain: requestedDomain,
                    authorName: requestedAuthorHint,
                    authorID: entityProfile.authorID,
                    profile: entityProfile
                )
            }
        }

        if (entityProfile.isPersonalSite || decoded.hasVerifiedPersonalPortrait),
           let rawAvatar = entityProfile.avatarURL,
           let avatarURL = URL(string: rawAvatar),
           !entityProfile.displayName.isEmpty {
            AuthorAvatarCache.store(
                url: avatarURL,
                authorID: entityProfile.authorID,
                itemID: "",
                authorName: entityProfile.displayName,
                domain: effectiveDomain
            )
            if !requestedDomain.isEmpty && requestedDomain != effectiveDomain {
                AuthorAvatarCache.store(
                    url: avatarURL,
                    authorID: entityProfile.authorID,
                    itemID: "",
                    authorName: requestedAuthorHint ?? entityProfile.displayName,
                    domain: requestedDomain
                )
            }
        }

        if allowBareDomainWrite,
           let cached = profile(forDomain: effectiveDomain) {
            return cached
        }
        return entityProfile
    }

    // MARK: - Cold-Fallback Essay Feed Card Builders

    public nonisolated static func fetchHTMLEssayIndex(
        url: URL,
        fallbackAuthor: String,
        fallbackDomain: String
    ) async throws -> [DiscoverCardItem] {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("ReaderPod/1.0 (+https://getreaderpod.app)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await ResilientHTTPClient.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RSSFeedFetcherError.parseFailed("Invalid HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw RSSFeedFetcherError.httpError(http.statusCode)
        }
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw RSSFeedFetcherError.parseFailed("Unable to decode HTML")
        }

        let pattern = #"<a\s+href="([a-zA-Z0-9_-]+\.html)"[^>]*>([^<]{4,120})</a>"#
        guard let regex = try? Regex(pattern).ignoresCase() else {
            return []
        }
        let matches = html.matches(of: regex)
        let skipFiles: Set<String> = ["index.html", "articles.html", "rss.html", "bio.html", "faq.html", "books.html", "lisp.html", "arc.html", "bel.html", "quotes.html", "info.html", "ind.html"]

        var results: [DiscoverCardItem] = []
        var seenHrefs = Set<String>()
        for match in matches {
            guard match.output.count >= 3,
                  let hrefSubstring = match.output[1].substring,
                  let titleSubstring = match.output[2].substring else {
                continue
            }
            let href = String(hrefSubstring)
            let lowerHref = href.lowercased()
            if skipFiles.contains(lowerHref) || seenHrefs.contains(lowerHref) { continue }
            let rawTitle = String(titleSubstring).trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawTitle.count >= 4,
                  let absoluteURL = URL(string: href, relativeTo: url)?.absoluteURL else {
                continue
            }
            seenHrefs.insert(lowerHref)
            let urlString = absoluteURL.absoluteString
            results.append(
                DiscoverCardItem(
                    id: "html-\(urlString)",
                    articleID: "html-\(urlString)",
                    canonicalURL: urlString,
                    sourceName: fallbackAuthor,
                    sourceDomain: fallbackDomain,
                    authors: [fallbackAuthor],
                    title: rawTitle,
                    summary: "",
                    detectedLanguage: "en",
                    translatedTitle: nil,
                    translatedSummary: nil,
                    readingTimeMinutes: 8,
                    coverImageURL: nil,
                    editorialTone: .slate,
                    topics: [],
                    reasonKind: .favoriteAuthor,
                    reasonLabel: "From \(fallbackAuthor)",
                    publishedAt: .distantPast,
                    blocks: []
                )
            )
            if results.count >= 20 { break }
        }
        return results
    }

    /// Converts a resolved registry article or podcast episode into a `DiscoverCardItem`,
    /// strictly preserving the item's OWN `sourceDomain`, `sourceName`, `contentKind`, and `audioURL`.
    public nonisolated static func makeDiscoverCard(
        from article: AuthorResolvedArticle,
        index: Int,
        fallbackAuthor: String,
        fallbackDomain: String,
        authorID: String? = nil,
        avatarURL: String? = nil
    ) -> DiscoverCardItem {
        let entryDomain: String = {
            let resolved = article.resolvedSourceDomain
            if !resolved.isEmpty { return resolved }
            return normalizedDomain(from: fallbackDomain)
        }()
        let entrySource: String = {
            if let raw = article.sourceName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            if !entryDomain.isEmpty {
                return entryDomain
            }
            return fallbackAuthor
        }()
        let parsedDate: Date = {
            guard let raw = article.publishedAt?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return .distantPast
            }
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
                ?? (try? Date.ISO8601FormatStyle().parse(raw))
                ?? .distantPast
        }()
        let stableID = article.url.isEmpty ? "resolved-\(fallbackDomain)-\(index)" : "resolved-\(article.url)"
        return DiscoverCardItem(
            id: stableID,
            articleID: stableID,
            canonicalURL: article.url,
            sourceName: entrySource,
            sourceDomain: entryDomain,
            authors: [fallbackAuthor],
            primaryAuthorID: authorID,
            authorAvatarURL: avatarURL,
            title: article.title,
            summary: article.summary ?? "",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: max(1, article.readingTimeMinutes ?? 8),
            coverImageURL: article.coverImageURL,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: "From \(fallbackAuthor)",
            publishedAt: parsedDate,
            blocks: [],
            contentKind: article.normalizedContentKind,
            audioURL: article.audioURL
        )
    }

    public nonisolated static func makeDiscoverCard(
        from entry: RSSFeedEntry,
        index: Int,
        fallbackAuthor: String,
        fallbackDomain: String,
        authorID: String? = nil,
        avatarURL: String? = nil
    ) -> DiscoverCardItem {
        let entryDomain: String = {
            if let url = URL(string: entry.link), let host = url.host, !host.isEmpty {
                return normalizedDomain(from: host)
            }
            return fallbackDomain
        }()
        let entryAuthor: String = {
            if let raw = entry.author?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            return fallbackAuthor
        }()
        let paragraphTexts = entry.paragraphs.isEmpty
            ? (entry.summary.isEmpty ? [] : [entry.summary])
            : entry.paragraphs
        let blocks = paragraphTexts.enumerated().map { offset, text in
            ContentBlock(locatorID: "rss-\(index)-p-\(offset)", position: offset, blockType: "paragraph", plainText: text)
        }
        let wordCount = paragraphTexts.joined(separator: " ").split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        let readingMinutes = max(1, min(60, Int(ceil(Double(max(wordCount, 220)) / 220.0))))
        let stableID = entry.link.isEmpty ? "rss-\(fallbackDomain)-\(index)" : "rss-\(entry.link)"
        return DiscoverCardItem(
            id: stableID,
            articleID: stableID,
            canonicalURL: entry.link,
            sourceName: entryAuthor,
            sourceDomain: entryDomain,
            authors: [entryAuthor],
            primaryAuthorID: authorID,
            authorAvatarURL: avatarURL,
            title: entry.title,
            summary: entry.summary,
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: readingMinutes,
            coverImageURL: entry.coverImageURL,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: "From \(entryAuthor)",
            publishedAt: entry.publishedAt ?? .distantPast,
            blocks: blocks
        )
    }

    // MARK: - Author Detail Presentation & Pagination Helpers

    public nonisolated static func validHTTPURL(_ raw: String) -> URL? {
        guard !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    public nonisolated static func normalizeFeedURL(_ raw: String) -> String {
        var normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    public nonisolated static func isMultiAuthorFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.lowercased()
        return lower.contains("/author/")
            || lower.contains("/authors/")
            || lower.contains("/profile/")
            || lower.contains("/column/")
    }

    public nonisolated static func makeDiscoverCards(
        from articles: [AuthorResolvedArticle],
        fallbackAuthor: String,
        fallbackDomain: String,
        authorID: String? = nil,
        avatarURL: String? = nil
    ) -> [DiscoverCardItem] {
        articles.enumerated().map { idx, article in
            makeDiscoverCard(
                from: article,
                index: idx,
                fallbackAuthor: fallbackAuthor,
                fallbackDomain: fallbackDomain,
                authorID: authorID,
                avatarURL: avatarURL
            )
        }
    }

    public nonisolated static func appendUniqueResolvedArticles(
        _ articles: [AuthorResolvedArticle],
        into cards: inout [DiscoverCardItem],
        fallbackAuthor: String,
        fallbackDomain: String,
        authorID: String?,
        avatarURL: String?
    ) -> Int {
        var existingURLKeys = Set(cards.map { AuthorRegistryCacheStore.canonicalArticleURLKey($0.canonicalURL) })
        var appendedCount = 0
        for (offset, article) in articles.enumerated() {
            let urlKey = AuthorRegistryCacheStore.canonicalArticleURLKey(article.url)
            if !urlKey.isEmpty && existingURLKeys.contains(urlKey) {
                continue
            }
            if !urlKey.isEmpty {
                existingURLKeys.insert(urlKey)
            }
            cards.append(
                makeDiscoverCard(
                    from: article,
                    index: cards.count + offset,
                    fallbackAuthor: fallbackAuthor,
                    fallbackDomain: fallbackDomain,
                    authorID: authorID,
                    avatarURL: avatarURL
                )
            )
            appendedCount += 1
        }
        return appendedCount
    }

    public nonisolated static func deduplicatedEssays(_ pools: [[DiscoverCardItem]]) -> [DiscoverCardItem] {
        var seenURLs: Set<String> = []
        var seenTitles: Set<String> = []
        var merged: [DiscoverCardItem] = []

        for pool in pools {
            for essay in pool {
                let urlKey = AuthorRegistryCacheStore.canonicalArticleURLKey(essay.canonicalURL)
                let titleKey = essay.title
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if !urlKey.isEmpty && seenURLs.contains(urlKey) { continue }
                if !titleKey.isEmpty && seenTitles.contains(titleKey) { continue }
                if !urlKey.isEmpty { seenURLs.insert(urlKey) }
                if !titleKey.isEmpty { seenTitles.insert(titleKey) }
                merged.append(essay)
            }
        }
        return merged
    }

    public nonisolated static func distinctSourceDomains(
        primaryDomain: String,
        profileDomains: [String]?,
        essays: [DiscoverCardItem]
    ) -> [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        let cleanPrimary = normalizedDomain(from: primaryDomain)
        if !cleanPrimary.isEmpty && seen.insert(cleanPrimary).inserted {
            ordered.append(cleanPrimary)
        }
        for raw in profileDomains ?? [] {
            let clean = normalizedDomain(from: raw)
            if !clean.isEmpty && seen.insert(clean).inserted {
                ordered.append(clean)
            }
        }
        for essay in essays {
            let clean = normalizedDomain(from: essay.sourceDomain.isEmpty ? essay.canonicalURL : essay.sourceDomain)
            if !clean.isEmpty && seen.insert(clean).inserted {
                ordered.append(clean)
            }
        }
        return ordered
    }

    public nonisolated static func availableContentKinds(
        profileKinds: [String]?,
        essays: [DiscoverCardItem]
    ) -> Set<String> {
        var kinds = Set(
            (profileKinds ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        for essay in essays {
            kinds.insert(essay.normalizedContentKind)
        }
        return kinds
    }

    public nonisolated static func headerSubtitle(
        distinctDomains: [String],
        displayedCount: Int,
        hasMore: Bool
    ) -> String {
        var parts: [String] = []
        if let primary = distinctDomains.first {
            parts.append(primary)
            let extraPlatforms = distinctDomains.count - 1
            if extraPlatforms > 0 {
                parts.append(extraPlatforms == 1 ? "+1 platform" : "+\(extraPlatforms) platforms")
            }
        }
        if displayedCount > 0 {
            if hasMore {
                parts.append("\(displayedCount)+ works")
            } else {
                parts.append(displayedCount == 1 ? "1 work" : "\(displayedCount) works")
            }
        }
        return parts.joined(separator: " · ")
    }

    public nonisolated static func rowSourceLabel(
        sourceName: String,
        sourceDomain: String,
        displayAuthorName: String
    ) -> String {
        let trimmedSource = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSource.isEmpty {
            let isRedundantAuthorFallback = !sourceDomain.isEmpty
                && AuthorRegistryCacheStore.isAuthorNameCompatible(requested: displayAuthorName, candidate: trimmedSource)
                && !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayAuthorName, domain: sourceDomain)
            if !isRedundantAuthorFallback {
                return trimmedSource
            }
        }
        return sourceDomain.isEmpty ? displayAuthorName : sourceDomain
    }

    public nonisolated static func essayMetadataLine(for essay: DiscoverCardItem, sourceLabel: String) -> String {
        var parts: [String] = []
        if !sourceLabel.isEmpty {
            parts.append(sourceLabel)
        }
        if essay.publishedAt != .distantPast {
            parts.append(essay.publishedAt.formatted(.dateTime.month(.abbreviated).day().year()))
        }
        parts.append("\(essay.readingTimeMinutes) min")
        return parts.joined(separator: " · ")
    }

    public static func resolveTargetXHandle(
        authorName: String,
        displayAuthorName: String,
        sourceArticleURLHint: String?,
        targetAuthorNames: Set<String>,
        store: ReaderPodAppStore
    ) -> String? {
        if let hintURL = sourceArticleURLHint,
           let handle = AuthorIdentityMatcher.extractXHandle(from: hintURL) {
            return handle
        }
        if let inline = AuthorIdentityMatcher.extractInlineXHandle(from: authorName)
            ?? AuthorIdentityMatcher.extractInlineXHandle(from: displayAuthorName) {
            return inline
        }
        for item in store.items {
            guard AuthorIdentityMatcher.isXHost(item.sourceDomain) || AuthorIdentityMatcher.isXHost(item.canonicalURL),
                  let handle = AuthorIdentityMatcher.extractXHandle(from: item.canonicalURL) else {
                continue
            }
            if AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetAuthorNames,
                targetDomain: "x.com",
                targetXHandle: nil,
                isMultiAuthorHost: true,
                itemAuthors: item.authors,
                itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain,
                itemCanonicalURL: item.canonicalURL
            ) {
                return handle
            }
        }
        return nil
    }

    public static func resolvePrimaryDomain(
        profile compatibleProfile: AuthorEntityProfile?,
        sourceDomainHint: String?,
        authorID: String?,
        authorName: String,
        store: ReaderPodAppStore
    ) -> String {
        if let profileDomain = compatibleProfile?.domain, !profileDomain.isEmpty {
            return profileDomain
        }
        if let hint = sourceDomainHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hint.isEmpty,
           !isSharedHostingDomain(hint) {
            return hint
        }
        if let localProfile = profile(forAuthorID: authorID, authorName: authorName, domain: sourceDomainHint),
           !localProfile.domain.isEmpty {
            return localProfile.domain
        }
        if let libraryDomain = store.items.first(where: {
            $0.authorsDisplay.caseInsensitiveCompare(authorName) == .orderedSame
                || $0.authors.contains(where: { $0.caseInsensitiveCompare(authorName) == .orderedSame })
        })?.sourceDomain, !libraryDomain.isEmpty {
            return libraryDomain
        }
        let curated = ArticleEditorialMetadata.authorEssays(for: authorName)
        if let essayDomain = curated.first(where: { card in
            card.authors.contains(where: { $0.localizedCaseInsensitiveContains(authorName) })
        })?.sourceDomain, !essayDomain.isEmpty {
            return essayDomain
        }
        let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ") {
            return trimmedAuthor
        }
        if let subDomain = store.subscriptions.first(where: {
            $0.title.caseInsensitiveCompare(authorName) == .orderedSame
        })?.siteDomain, !subDomain.isEmpty {
            return subDomain
        }
        return ""
    }

    public static func matchingLocalEssays(
        store: ReaderPodAppStore,
        targetAuthorNames: Set<String>,
        normalizedDomain: String,
        targetXHandle: String?,
        isMultiAuthorHost: Bool,
        displayAuthorName: String,
        effectiveAuthorID: String?,
        resolvedAvatarURL: URL?
    ) -> [DiscoverCardItem] {
        let libraryMatches: [DiscoverCardItem] = store.items.compactMap { item in
            guard AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetAuthorNames,
                targetDomain: normalizedDomain,
                targetXHandle: targetXHandle,
                isMultiAuthorHost: isMultiAuthorHost,
                itemAuthors: item.authors,
                itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain,
                itemCanonicalURL: item.canonicalURL
            ) else {
                return nil
            }
            let rowArtworkURL = ArticleEditorialMetadata.heroImageURL(for: item)?.absoluteString
                ?? item.authorAvatarURL
                ?? AuthorAvatarCache.url(authorID: item.authorID, itemID: item.id, authorName: item.authorsDisplay, domain: item.sourceDomain)?.absoluteString
            let itemContentKind: String = switch item.sourceType {
            case .podcast: "podcast"
            case .xArticle: "x_article"
            case .youtube: "video"
            default: "article"
            }
            return DiscoverCardItem(
                id: "local-\(item.id)",
                articleID: item.articleID,
                canonicalURL: item.canonicalURL,
                sourceName: item.authorsDisplay.isEmpty ? displayAuthorName : item.authorsDisplay,
                sourceDomain: item.sourceDomain,
                authors: item.authors.isEmpty ? [displayAuthorName] : item.authors,
                primaryAuthorID: item.authorID ?? effectiveAuthorID,
                authorAvatarURL: item.authorAvatarURL ?? resolvedAvatarURL?.absoluteString,
                title: item.title,
                summary: item.summary,
                detectedLanguage: "en",
                translatedTitle: nil,
                translatedSummary: nil,
                readingTimeMinutes: max(1, item.estimatedMinutes),
                coverImageURL: rowArtworkURL,
                editorialTone: .slate,
                topics: item.tags,
                reasonKind: .favoriteAuthor,
                reasonLabel: "From \(displayAuthorName)",
                publishedAt: item.publishedAt ?? item.savedAt,
                blocks: item.blocks,
                contentKind: itemContentKind,
                audioURL: item.sourceType == .podcast ? item.canonicalURL : nil
            )
        }
        let discoverPool = store.liveDiscoverSections.flatMap(\.items) + store.discoverCatalog.flatMap(\.items)
        let discoverMatches = discoverPool.filter { card in
            AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetAuthorNames,
                targetDomain: normalizedDomain,
                targetXHandle: targetXHandle,
                isMultiAuthorHost: isMultiAuthorHost,
                itemAuthors: card.authors,
                itemAuthorsDisplay: card.primaryAuthor,
                itemDomain: card.sourceDomain,
                itemCanonicalURL: card.canonicalURL
            )
        }
        return libraryMatches + discoverMatches
    }

    public static func resolveRowArtworkURL(
        for essay: DiscoverCardItem,
        rowDomain: String,
        displayAuthorName: String,
        normalizedDomain: String,
        targetAuthorNames: Set<String>,
        targetXHandle: String?,
        isMultiAuthorHost: Bool,
        effectiveAuthorID: String?,
        resolvedAvatarURL: URL?
    ) -> URL? {
        if let cover = essay.coverImageURL, let coverURL = URL(string: cover) {
            return coverURL
        }
        if essay.isPodcast
            || isMultiAuthorHost
            || AuthorIdentityMatcher.isSharedHostingDomain(rowDomain)
            || !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayAuthorName, domain: rowDomain) {
            return nil
        }
        if let cachedRowAvatar = AuthorAvatarCache.url(
            authorID: essay.primaryAuthorID ?? effectiveAuthorID,
            itemID: essay.articleID,
            authorName: essay.primaryAuthor,
            domain: rowDomain
        ) {
            return cachedRowAvatar
        }
        let isVerifiedAuthorArticle = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: targetAuthorNames,
            targetDomain: normalizedDomain,
            targetXHandle: targetXHandle,
            isMultiAuthorHost: isMultiAuthorHost,
            itemAuthors: essay.authors,
            itemAuthorsDisplay: essay.primaryAuthor,
            itemDomain: rowDomain,
            itemCanonicalURL: essay.canonicalURL
        )
        return isVerifiedAuthorArticle ? resolvedAvatarURL : nil
    }

    public static func fetchColdFallbackEssays(
        feedURLs: [URL],
        fallbackAuthor: String,
        fallbackDomain: String,
        authorID: String?,
        avatarURL: String?
    ) async -> (cards: [DiscoverCardItem], discoveredFeedURL: String?, lastError: Error?) {
        var lastError: Error? = nil
        for feedURL in feedURLs {
            if Task.isCancelled { return ([], nil, nil) }
            if feedURL.pathExtension.lowercased() == "html" {
                do {
                    let htmlCards = try await fetchHTMLEssayIndex(
                        url: feedURL,
                        fallbackAuthor: fallbackAuthor,
                        fallbackDomain: fallbackDomain
                    )
                    if !htmlCards.isEmpty {
                        return (htmlCards, nil, nil)
                    }
                } catch {
                    lastError = error
                    logger.debug("HTML essay index fetch failed for \(feedURL.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                continue
            }
            do {
                let (parsed, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                    from: feedURL.absoluteString,
                    maxEntries: 20
                )
                if !parsed.entries.isEmpty {
                    let cards = parsed.entries.enumerated().map { idx, entry in
                        makeDiscoverCard(
                            from: entry,
                            index: idx,
                            fallbackAuthor: fallbackAuthor,
                            fallbackDomain: fallbackDomain,
                            authorID: authorID,
                            avatarURL: avatarURL
                        )
                    }
                    return (cards, resolvedURL.absoluteString, nil)
                }
            } catch {
                lastError = error
                logger.debug("Live RSS fetch failed for \(feedURL.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return ([], nil, lastError)
    }

    public nonisolated static func isMultiAuthorHost(
        normalizedDomain: String,
        displayAuthorName: String,
        profile: AuthorEntityProfile?
    ) -> Bool {
        if AuthorIdentityMatcher.isSharedHostingDomain(normalizedDomain) {
            return true
        }
        if let profile {
            if !profile.isPersonalSite { return true }
            if let profileFeed = profile.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !profileFeed.isEmpty,
               isMultiAuthorFeedURL(profileFeed) {
                return true
            }
            return false
        }
        return !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayAuthorName, domain: normalizedDomain)
    }

    public static func resolvedAvatarURL(
        profile: AuthorEntityProfile?,
        avatarHint: String?,
        authorID: String?,
        displayAuthorName: String,
        normalizedDomain: String,
        sourceDomainHint: String?
    ) -> URL? {
        if let raw = profile?.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = validHTTPURL(raw) {
            return url
        }
        if let hint = avatarHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = validHTTPURL(hint) {
            return url
        }
        return AuthorAvatarCache.url(
            authorID: authorID,
            itemID: "",
            authorName: displayAuthorName,
            domain: normalizedDomain.isEmpty ? sourceDomainHint : normalizedDomain
        )
    }

    public static func findExistingSubscription(
        in subscriptions: [FeedSubscriptionItem],
        resolvedFeedURL: String?,
        isMultiAuthorHost: Bool,
        normalizedDomain: String,
        displayAuthorName: String,
        authorName: String,
        authorID: String? = nil
    ) -> FeedSubscriptionItem? {
        let cleanAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !cleanAuthorID.isEmpty,
           let byAuthorID = subscriptions.first(where: {
               $0.authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == cleanAuthorID
           }) {
            return byAuthorID
        }

        if let feedURL = resolvedFeedURL {
            let normalizedTargetFeed = AuthorIdentityMatcher.normalizedFeedURL(feedURL)
            if !normalizedTargetFeed.isEmpty,
               let byFeed = subscriptions.first(where: {
                   AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) == normalizedTargetFeed
               }) {
                return byFeed
            }
        }

        let normDisplay = AuthorIdentityMatcher.normalizedAuthorName(displayAuthorName)
        let normRaw = AuthorIdentityMatcher.normalizedAuthorName(authorName)
        let cleanTargetDomain = Self.normalizedDomain(from: normalizedDomain)

        return subscriptions.first { sub in
            let subDomain = Self.normalizedDomain(from: sub.siteDomain)
            let subAuthorID = sub.authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if !cleanAuthorID.isEmpty && !subAuthorID.isEmpty && cleanAuthorID != subAuthorID {
                return false
            }

            // 1. Personal single-author site match by exact domain (never on multi-author/shared hosts)
            if !isMultiAuthorHost,
               !cleanTargetDomain.isEmpty,
               !AuthorIdentityMatcher.isSharedHostingDomain(cleanTargetDomain),
               !isMultiAuthorFeedURL(sub.feedURL),
               subDomain == cleanTargetDomain {
                return true
            }

            // 2. Composite (domain + normalized author name) match — prevents same-name collisions across domains
            let subNormTitle = AuthorIdentityMatcher.normalizedAuthorName(sub.title)
            let nameMatches = (!normDisplay.isEmpty && subNormTitle == normDisplay)
                || (!normRaw.isEmpty && subNormTitle == normRaw)
            guard nameMatches else { return false }

            if !cleanTargetDomain.isEmpty && !subDomain.isEmpty {
                return subDomain == cleanTargetDomain
            }
            return cleanTargetDomain.isEmpty
        }
    }

    public nonisolated static func reportIssueMailURL(authorName: String, domain: String) -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@getreaderpod.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "ReaderPod Author Issue: \(authorName)"),
            URLQueryItem(name: "body", value: "Author: \(authorName)\nDomain: \(domain)\n\nDescribe the issue:\n")
        ]
        return components.url
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

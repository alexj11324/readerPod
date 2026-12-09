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
        identityConflict: Bool = false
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
            identityConflict: identityConflict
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
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await ResilientHTTPClient.shared.data(for: request)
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
                reason: "author_resolve_network_error:\(error.localizedDescription)"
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
                identityConflict: entityProfile.identityConflict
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
                identityConflict: entityProfile.identityConflict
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
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

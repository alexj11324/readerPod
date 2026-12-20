import CryptoKit
import Foundation

// MARK: - Canonical Followed Source Kind (Signal-Driven, D9 Compliant)

public enum FollowedSourceKind: String, Codable, Hashable, CaseIterable, Sendable {
    case writer
    case feed
    case newsletter

    public var singularLabel: String {
        switch self {
        case .writer:
            return String(localized: "Writer", bundle: .module, comment: "Singular label for a followed writer source")
        case .feed:
            return String(localized: "Feed", bundle: .module, comment: "Singular label for a followed RSS/Atom feed source")
        case .newsletter:
            return String(localized: "Newsletter", bundle: .module, comment: "Singular label for a followed newsletter source")
        }
    }

    public var pluralFilterLabel: String {
        switch self {
        case .writer:
            return String(localized: "Writers", bundle: .module, comment: "Plural filter label for followed writers")
        case .feed:
            return String(localized: "Feeds", bundle: .module, comment: "Plural filter label for followed feeds")
        case .newsletter:
            return String(localized: "Newsletters", bundle: .module, comment: "Plural filter label for followed newsletters")
        }
    }
}

// MARK: - Canonical Shared-Hosting & Author Identity Matcher

/// Single source of truth for shared-hosting domain isolation and strict author-to-article matching.
/// Prevents multi-author platforms (e.g. `x.com`, `medium.com`, `substack.com`, `github.com`) from
/// matching articles written by completely different authors solely because they share the same host.
public enum AuthorIdentityMatcher {
    private static let uuidV5NamespacePrefix = "readerpod:author:v2:"

    /// Canonical set of multi-tenant UGC hosting platform apexes (social networks, code hosts,
    /// podcast directories, multi-user blogging platforms).
    /// NEVER add editorial newspapers or magazines here — publications are isolated fail-closed via
    /// explicit-author conflict checks in `matchesArticle(...)` and server-verified `isPersonalSite`.
    public static let sharedHostingDomains: Set<String> = [
        "x.com",
        "twitter.com",
        "medium.com",
        "substack.com",
        "youtube.com",
        "youtu.be",
        "github.com",
        "mp.weixin.qq.com",
        "zhihu.com",
        "reddit.com",
        "linkedin.com",
        "notion.site",
        "mirror.xyz",
        "paragraph.xyz",
        "beehiiv.com",
        "ghost.io",
        "podcasts.apple.com",
        "open.spotify.com",
        "podcasts.beehiiv.com"
    ]

    /// Platform roots whose subdomains (e.g. `mobile.twitter.com`, `m.youtube.com`, `old.reddit.com`)
    /// are also shared-hosting platforms rather than personal blogs.
    private static let subdomainSharedHostingRoots: Set<String> = [
        "x.com",
        "twitter.com",
        "youtube.com",
        "reddit.com",
        "linkedin.com",
        "zhihu.com"
    ]

    /// Newsletter delivery platform hosting suffixes (protocol/infrastructure boundary, NOT editorial publications).
    private static let newsletterPlatformSuffixes: Set<String> = [
        "substack.com",
        "beehiiv.com",
        "buttondown.email",
        "buttondown.com",
        "ghost.io",
        "convertkit.com"
    ]

    private static let reservedXPathSegments: Set<String> = [
        "compose",
        "explore",
        "hashtag",
        "home",
        "i",
        "intent",
        "login",
        "messages",
        "notifications",
        "privacy",
        "search",
        "settings",
        "share",
        "signup",
        "status",
        "tos",
        "widgets"
    ]

    /// Normalizes a raw domain or URL string into a lowercase host without `www.`.
    /// Also maps `rsshub://<namespace>/<path>` routes to their canonical upstream site domain.
    public static func normalizedDomain(from raw: String) -> String {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !candidate.isEmpty else { return "" }

        if FeedURLValidator.isRssHubScheme(candidate) {
            return FeedURLValidator.siteDomain(forFeedURL: candidate) ?? ""
        }

        if candidate.contains("://"),
           let url = URL(string: candidate),
           let host = url.host?.lowercased() {
            candidate = host
        } else {
            if let slashIdx = candidate.firstIndex(of: "/") {
                candidate = String(candidate[..<slashIdx])
            }
            if let colonIdx = candidate.firstIndex(of: ":") {
                candidate = String(candidate[..<colonIdx])
            }
        }

        if candidate.hasPrefix("www.") {
            candidate = String(candidate.dropFirst(4))
        }
        return candidate.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    /// Multi-tenant UGC / social / blogging / podcast hosting platform suffixes where a host's
    /// favicon represents the shared hosting platform rather than an individual writer's site.
    /// Strictly protocol/hosting platforms — NEVER editorial newspapers/magazines (AGENTS.md D9).
    private static let multiTenantPlatformSuffixes: Set<String> = [
        "substack.com",
        "medium.com",
        "x.com",
        "twitter.com",
        "youtube.com",
        "youtu.be",
        "github.com",
        "zhihu.com",
        "mp.weixin.qq.com",
        "wordpress.com",
        "blogspot.com",
        "blogger.com",
        "note.com",
        "zenn.dev",
        "qiita.com",
        "hatenablog.com",
        "hatenablog.jp",
        "hatenadiary.com",
        "hatenadiary.jp",
        "podcasts.apple.com",
        "open.spotify.com",
        "beehiiv.com",
        "ghost.io",
        "notion.site",
        "mirror.xyz",
        "paragraph.xyz",
        "reddit.com",
        "linkedin.com"
    ]

    /// Returns `true` if `rawDomain` is a shared-hosting / multi-author platform.
    public static func isSharedHostingDomain(_ rawDomain: String) -> Bool {
        let domain = normalizedDomain(from: rawDomain)
        guard !domain.isEmpty else { return false }
        if sharedHostingDomains.contains(domain) {
            return true
        }
        for root in subdomainSharedHostingRoots where domain.hasSuffix(".\(root)") {
            return true
        }
        return false
    }

    /// Returns `true` when `rawDomain` (or any subdomain of it) belongs to a multi-tenant UGC,
    /// social, blogging, or podcast hosting platform (e.g. `substack.com`, `foo.substack.com`,
    /// `medium.com`, `x.com`, `wordpress.com`, `blogspot.com`, `hatenablog.com`, `zenn.dev`, `qiita.com`).
    public static func isMultiTenantPlatformHost(_ rawDomain: String) -> Bool {
        let domain = normalizedDomain(from: rawDomain)
        guard !domain.isEmpty else { return false }
        if isSharedHostingDomain(domain) {
            return true
        }
        for suffix in multiTenantPlatformSuffixes {
            if domain == suffix || domain.hasSuffix(".\(suffix)") {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `feedURL` uses an explicit author-scoped path segment (`/author/`, `/column/`, etc.).
    public static func isAuthorScopedFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("/author/")
            || lower.contains("/authors/")
            || lower.contains("/profile/")
            || lower.contains("/column/")
            || lower.contains("/by/")
    }

    /// Normalizes a feed URL into a canonical lowercase identifier for deduplication and subscription matching.
    /// Supports both `http(s)://` feed URLs and strict `rsshub://<namespace>/<path>` routes.
    public static func normalizedFeedURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if FeedURLValidator.isRssHubScheme(trimmed) {
            if let parsed = FeedURLValidator.parseRssHubRoute(trimmed) {
                return parsed.canonicalURL.lowercased()
            }
            var fallback = trimmed.lowercased()
            while fallback.count > 1 && fallback.hasSuffix("/") {
                fallback.removeLast()
            }
            return fallback
        }
        if var components = URLComponents(string: trimmed) {
            components.scheme = components.scheme?.lowercased()
            if let host = components.host?.lowercased() {
                components.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            }
            components.fragment = nil
            var result = (components.string ?? trimmed).lowercased()
            while result.count > 1 && result.hasSuffix("/") {
                result.removeLast()
            }
            return result
        }
        var fallback = trimmed.lowercased()
        while fallback.count > 1 && fallback.hasSuffix("/") {
            fallback.removeLast()
        }
        return fallback
    }

    /// Derives a deterministic canonical `feed_id` from a normalized feed URL.
    public static func canonicalFeedID(for feedURL: String) -> String {
        let normalized = normalizedFeedURL(feedURL)
        guard !normalized.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "feed_\(hex)"
    }

    /// Normalizes an author name into the exact hyphenated slug used by Edge `normalizeAuthorKeySlug`.
    public static func authorKeySlug(from raw: String?) -> String {
        guard let raw else { return "" }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while cleaned.hasPrefix("@") {
            cleaned.removeFirst()
        }
        var tokens: [String] = []
        var current = ""
        for scalar in cleaned.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        let joined = tokens.joined(separator: "-")
        return String(joined.prefix(120))
    }

    /// Computes a deterministic RFC-4122 UUID v5 `author_id` with exact byte-for-byte parity
    /// with Cloudflare Edge `infra/workers/author-registry.ts` `computeCompositeAuthorId`.
    public static func deterministicAuthorID(
        domain rawDomain: String,
        authorName: String?,
        isPersonalSite: Bool = false,
        handle: String? = nil
    ) -> String {
        let cleanDomain = normalizedDomain(from: rawDomain).isEmpty ? "unknown.invalid" : normalizedDomain(from: rawDomain)
        let slugName = authorKeySlug(from: authorName)
        var cleanHandle = (handle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while cleanHandle.hasPrefix("@") {
            cleanHandle.removeFirst()
        }

        let seed: String
        if !slugName.isEmpty {
            seed = "\(uuidV5NamespacePrefix)writer:\(cleanDomain)::\(slugName)"
        } else if !cleanHandle.isEmpty {
            seed = "\(uuidV5NamespacePrefix)handle:\(cleanDomain)::\(cleanHandle)"
        } else if isPersonalSite {
            seed = "\(uuidV5NamespacePrefix)site:\(cleanDomain)"
        } else {
            seed = "\(uuidV5NamespacePrefix)publisher:\(cleanDomain)"
        }

        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        var bytes = Array(digest.prefix(16))
        if bytes.count < 16 {
            bytes.append(contentsOf: repeatElement(UInt8(0), count: 16 - bytes.count))
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let p1 = hex.prefix(8)
        let p2 = hex.dropFirst(8).prefix(4)
        let p3 = hex.dropFirst(12).prefix(4)
        let p4 = hex.dropFirst(16).prefix(4)
        let p5 = hex.dropFirst(20).prefix(12)
        return "\(p1)-\(p2)-\(p3)-\(p4)-\(p5)"
    }

    /// Signal-driven, fail-closed classification of a followed source into `.writer`, `.newsletter`, or `.feed`.
    /// ZERO hardcoded editorial publication or writer domain lists (AGENTS.md D9).
    public static func inferSourceKind(
        feedURL: String,
        siteDomain: String,
        title: String,
        authorID: String? = nil,
        isPersonalSite: Bool = false
    ) -> FollowedSourceKind {
        let lowerURL = feedURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerURL.hasPrefix("readerpod-mail://") || lowerURL.hasPrefix("mailto:") || lowerURL.hasPrefix("gmail://") {
            return .newsletter
        }
        if let authorID, !authorID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .writer
        }
        if isAuthorScopedFeedURL(lowerURL) || isPersonalSite {
            return .writer
        }
        let cleanDomain = normalizedDomain(from: siteDomain.isEmpty ? feedURL : siteDomain)
        let lowerTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerTitle.contains("newsletter") {
            return .newsletter
        }
        if newsletterPlatformSuffixes.contains(where: { cleanDomain == $0 || cleanDomain.hasSuffix(".\($0)") }) {
            return .newsletter
        }
        return .feed
    }

    /// Signal-driven check returning `true` when an author/publication name corresponds to the domain brand
    /// itself (e.g. `"Paul Graham"` ↔ `"paulgraham.com"`, `"The Guardian"` ↔ `"theguardian.com"`),
    /// and `false` for individual contributors on unrelated domains (e.g. `"Hannah Wohl"` ↔ `"theguardian.com"`).
    public static func authorMatchesSiteDomain(authorName: String, domain rawDomain: String) -> Bool {
        let cleanDomain = normalizedDomain(from: rawDomain)
        let trimmed = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDomain.isEmpty, !trimmed.isEmpty else { return false }
        let lowerAuthor = trimmed.lowercased()
        if lowerAuthor == cleanDomain || lowerAuthor == "www.\(cleanDomain)" {
            return true
        }
        let domainCore = cleanDomain
            .split(separator: ".")
            .first
            .map(String.init)?
            .filter { $0.isLetter || $0.isNumber } ?? ""
        guard domainCore.count >= 3 else { return false }
        let strippedLeadingThe = lowerAuthor.hasPrefix("the ") ? String(lowerAuthor.dropFirst(4)) : lowerAuthor
        let words = strippedLeadingThe
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { !$0.isEmpty }
        if words.count >= 3 {
            let acronym = words.compactMap(\.first).map(String.init).joined()
            if acronym == domainCore {
                return true
            }
            if let lastWord = words.last {
                let prefixInitials = words.dropLast().compactMap(\.first).map(String.init).joined()
                if "\(prefixInitials)\(lastWord)" == domainCore {
                    return true
                }
            }
        }
        let compact = strippedLeadingThe.filter { $0.isLetter || $0.isNumber }
        guard compact.count >= 3 else { return false }
        return compact == domainCore || compact.contains(domainCore) || domainCore.contains(compact)
    }

    /// Returns `true` when `candidate` is an explicit human/author byline rather than an empty value
    /// or a raw domain/brand fallback string.
    private static func isExplicitDistinctByline(_ candidate: String, domain: String) -> Bool {
        let normalized = normalizedAuthorName(candidate)
        guard !normalized.isEmpty else { return false }
        let cleanDomain = normalizedDomain(from: domain)
        if !cleanDomain.isEmpty && (normalized == cleanDomain || normalized == "www.\(cleanDomain)") {
            return false
        }
        if normalized.contains(".") && !normalized.contains(" ") {
            return false
        }
        return true
    }

    /// Returns `true` if `rawDomain` is X / Twitter (`x.com`, `twitter.com`, or their subdomains).
    public static func isXHost(_ rawDomain: String) -> Bool {
        let domain = normalizedDomain(from: rawDomain)
        return domain == "x.com"
            || domain.hasSuffix(".x.com")
            || domain == "twitter.com"
            || domain.hasSuffix(".twitter.com")
    }

    /// Extracts a valid lowercase X/Twitter handle (without `@`) from a canonical URL such as
    /// `https://x.com/dkundel/status/123456`.
    public static func extractXHandle(from urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let host = url.host,
              isXHost(host) else {
            return nil
        }

        let segments = url.pathComponents
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }
            .filter { !$0.isEmpty }
        guard let first = segments.first else { return nil }
        return sanitizeXHandle(first)
    }

    /// Extracts an inline `@handle` from an author label such as `"Dominik Kundel (@dkundel)"` or `"@dkundel"`.
    public static func extractInlineXHandle(from authorText: String) -> String? {
        let trimmed = authorText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"@([A-Za-z0-9_]{1,15})\b"#
        guard let regex = try? Regex(pattern),
              let match = trimmed.firstMatch(of: regex),
              match.output.count >= 2,
              let sub = match.output[1].substring else {
            return nil
        }
        return sanitizeXHandle(String(sub))
    }

    /// Sanitizes a raw handle string into a lowercase X handle (1..15 alphanumeric/underscore chars).
    public static func sanitizeXHandle(_ raw: String?) -> String? {
        guard var candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !candidate.isEmpty else {
            return nil
        }
        if candidate.hasPrefix("@") {
            candidate.removeFirst()
        }
        guard (1...15).contains(candidate.count),
              !reservedXPathSegments.contains(candidate),
              candidate.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || $0 == "_"
              }) else {
            return nil
        }
        return candidate
    }

    /// Normalizes an author name for strict identity comparison (lowercased, collapsed spaces,
    /// strips trailing `(@handle)` suffix and leading `@`).
    public static func normalizedAuthorName(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }

        if let regex = try? Regex(#"\s*\(@[A-Za-z0-9_]{1,15}\)\s*$"#) {
            cleaned = cleaned.replacing(regex, with: "")
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("@") {
            cleaned.removeFirst()
        }
        return cleaned
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Strict article-to-author matching with canonical `author_id`, same-name cross-domain
    /// disambiguation, and shared-hosting domain isolation.
    ///
    /// - When both `targetAuthorID` and `itemAuthorID` are non-empty, they are authoritative:
    ///   matching IDs return `true`; distinct IDs immediately fail closed (`false`) even if the
    ///   two authors share the exact same display name.
    /// - When `requireDomainScopeWhenIDMissing` is `true` and `itemAuthorID` is absent, a name-only
    ///   match requires the item's domain to appear in `knownTargetDomains ∪ {targetDomain}` (preventing
    ///   same-name distinct authors on unrelated sites from colliding while permitting verified
    ///   multi-publication authors whose `sourceDomains` list all verified publications).
    public static func matchesArticle(
        targetAuthorNames: Set<String>,
        targetDomain: String,
        targetXHandle: String? = nil,
        isMultiAuthorHost: Bool = false,
        itemAuthors: [String],
        itemAuthorsDisplay: String = "",
        itemDomain: String,
        itemCanonicalURL: String,
        targetAuthorID: String? = nil,
        itemAuthorID: String? = nil,
        knownTargetDomains: Set<String> = [],
        requireDomainScopeWhenIDMissing: Bool = false
    ) -> Bool {
        let cleanTargetID = targetAuthorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cleanItemID = itemAuthorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        // 0. Canonical author_id is authoritative when both sides carry it.
        if !cleanTargetID.isEmpty && !cleanItemID.isEmpty {
            return cleanTargetID == cleanItemID
        }

        let cleanTargetDomain = normalizedDomain(from: targetDomain)
        let cleanItemDomain = normalizedDomain(from: itemDomain)
        let urlHostDomain = normalizedDomain(from: itemCanonicalURL)
        let effectiveItemDomain = cleanItemDomain.isEmpty ? urlHostDomain : cleanItemDomain

        var allowedDomains = Set(knownTargetDomains.map(normalizedDomain(from:)).filter { !$0.isEmpty })
        if !cleanTargetDomain.isEmpty {
            allowedDomains.insert(cleanTargetDomain)
        }

        let normalizedTargets = Set(
            targetAuthorNames
                .map(normalizedAuthorName)
                .filter { !$0.isEmpty }
        )

        var targetHandles: Set<String> = []
        if let sanitized = sanitizeXHandle(targetXHandle) {
            targetHandles.insert(sanitized)
        }
        for name in targetAuthorNames {
            if let inlineHandle = extractInlineXHandle(from: name) {
                targetHandles.insert(inlineHandle)
            }
        }

        // 1. Strict author name / inline handle match
        var candidateAuthorStrings = itemAuthors
        let trimmedDisplay = itemAuthorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDisplay.isEmpty {
            candidateAuthorStrings.append(trimmedDisplay)
        }

        for candidate in candidateAuthorStrings {
            if !targetHandles.isEmpty,
               let candidateHandle = extractInlineXHandle(from: candidate),
               targetHandles.contains(candidateHandle) {
                return true
            }
            let normalizedCandidate = normalizedAuthorName(candidate)
            if !normalizedCandidate.isEmpty && normalizedTargets.contains(normalizedCandidate) {
                if requireDomainScopeWhenIDMissing,
                   !allowedDomains.isEmpty,
                   !effectiveItemDomain.isEmpty,
                   !allowedDomains.contains(effectiveItemDomain) {
                    // Fail-closed same-name disambiguation: unrelated domain not verified via same_as / sourceDomains.
                    continue
                }
                return true
            }
        }

        // 2. X handle match via canonicalURL (e.g. `https://x.com/dkundel/status/...`)
        if !targetHandles.isEmpty,
           let urlHandle = extractXHandle(from: itemCanonicalURL),
           targetHandles.contains(urlHandle) {
            return true
        }

        // 3. Domain match — FAIL-CLOSED & SIGNAL-DRIVEN (ZERO hardcoded newspaper lists):
        //    a) STRICTLY FORBIDDEN on shared-hosting platforms or explicit multi-author hosts.
        //    b) STRICTLY FORBIDDEN whenever the item declares an explicit human byline that did NOT match
        //       `targetAuthorNames` in Step 1.
        if !normalizedTargets.isEmpty {
            let hasConflictingExplicitAuthor = candidateAuthorStrings.contains {
                isExplicitDistinctByline($0, domain: effectiveItemDomain)
            }
            if hasConflictingExplicitAuthor {
                return false
            }
        }

        let domainIsSharedOrMulti = isMultiAuthorHost
            || isSharedHostingDomain(cleanTargetDomain)
            || isSharedHostingDomain(effectiveItemDomain)
            || isSharedHostingDomain(urlHostDomain)

        guard !domainIsSharedOrMulti,
              !cleanTargetDomain.isEmpty,
              effectiveItemDomain == cleanTargetDomain else {
            return false
        }
        return true
    }
}


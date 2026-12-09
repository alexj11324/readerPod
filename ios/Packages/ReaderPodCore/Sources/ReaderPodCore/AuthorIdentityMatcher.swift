import Foundation

// MARK: - Canonical Shared-Hosting & Author Identity Matcher

/// Single source of truth for shared-hosting domain isolation and strict author-to-article matching.
/// Prevents multi-author platforms (e.g. `x.com`, `medium.com`, `substack.com`, `github.com`) from
/// matching articles written by completely different authors solely because they share the same host.
public enum AuthorIdentityMatcher {
    /// Canonical set of shared-hosting / multi-author domains.
    /// Articles on these hosts MUST NEVER match an author purely by `sourceDomain`.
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
    public static func normalizedDomain(from raw: String) -> String {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !candidate.isEmpty else { return "" }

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

    /// Strict article-to-author matching with shared-hosting domain isolation.
    ///
    /// - When `targetDomain` or `itemDomain` is a shared-hosting domain (such as `x.com`),
    ///   articles are NEVER matched by domain equality. They match ONLY when:
    ///   1. A normalized item author matches one of `targetAuthorNames`, OR
    ///   2. `targetXHandle` matches the handle extracted from `itemCanonicalURL` or item author text.
    public static func matchesArticle(
        targetAuthorNames: Set<String>,
        targetDomain: String,
        targetXHandle: String? = nil,
        isMultiAuthorHost: Bool = false,
        itemAuthors: [String],
        itemAuthorsDisplay: String = "",
        itemDomain: String,
        itemCanonicalURL: String
    ) -> Bool {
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

        // 1. Strict author name match
        var candidateAuthorStrings = itemAuthors
        let trimmedDisplay = itemAuthorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDisplay.isEmpty {
            candidateAuthorStrings.append(trimmedDisplay)
        }

        for candidate in candidateAuthorStrings {
            let normalizedCandidate = normalizedAuthorName(candidate)
            if !normalizedCandidate.isEmpty && normalizedTargets.contains(normalizedCandidate) {
                return true
            }
            if !targetHandles.isEmpty,
               let candidateHandle = extractInlineXHandle(from: candidate),
               targetHandles.contains(candidateHandle) {
                return true
            }
        }

        // 2. X handle match via canonicalURL (e.g. `https://x.com/dkundel/status/...`)
        if !targetHandles.isEmpty,
           let urlHandle = extractXHandle(from: itemCanonicalURL),
           targetHandles.contains(urlHandle) {
            return true
        }

        // 3. Domain match — STRICTLY FORBIDDEN on shared-hosting or multi-author hosts
        let cleanTargetDomain = normalizedDomain(from: targetDomain)
        let cleanItemDomain = normalizedDomain(from: itemDomain)
        let urlHostDomain = normalizedDomain(from: itemCanonicalURL)
        let effectiveItemDomain = cleanItemDomain.isEmpty ? urlHostDomain : cleanItemDomain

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

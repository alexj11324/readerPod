#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// MARK: - Dual-Track Feed URL Validator (`http(s)://` + `rsshub://`)

/// Single source of truth for validating and normalizing both standard third-party
/// `http(s)://` RSS/Atom/JSON/website URLs and abstract `rsshub://<namespace>/<path>` routes.
///
/// Security & D9 invariants:
/// - Strict `rsshub://` grammar rejects path traversal (`..`), empty segments (`//`),
///   userinfo/credentials, whitespace/control chars, and internal admin paths (`/api/*`, `/__internal/*`).
/// - Small protocol-adapter namespace-to-domain table maps platform routes (`github`, `youtube`,
///   `telegram`, `bilibili`, `sspai`, etc.) to their upstream site domain without any editorial
///   newspaper/magazine whitelist.
public enum FeedURLValidator {
    public enum Transport: String, Codable, Equatable, Hashable, Sendable {
        case directRSS = "direct_rss"
        case rsshub = "rsshub"
    }

    public struct ParsedRssHubRoute: Equatable, Hashable, Sendable {
        public let namespace: String
        public let path: String
        public let canonicalURL: String
        public let siteDomain: String?
        public let upstreamSiteURL: URL?

        public init(
            namespace: String,
            path: String,
            canonicalURL: String,
            siteDomain: String?,
            upstreamSiteURL: URL?
        ) {
            self.namespace = namespace
            self.path = path
            self.canonicalURL = canonicalURL
            self.siteDomain = siteDomain
            self.upstreamSiteURL = upstreamSiteURL
        }
    }

    /// Protocol-adapter map from RSSHub route namespaces to upstream web origins.
    /// Aligned 1:1 with Edge `infra/workers/rsshub-route.ts` and Django `backend/apps/ingestion/feed_url.py`.
    private static let rssHubNamespaceDomains: [String: String] = [
        "sspai": "sspai.com",
        "github": "github.com",
        "youtube": "youtube.com",
        "telegram": "t.me",
        "bilibili": "bilibili.com",
        "zhihu": "zhihu.com",
        "36kr": "36kr.com",
        "v2ex": "v2ex.com",
        "ithome": "ithome.com",
        "juejin": "juejin.cn",
        "nasa": "apod.nasa.gov",
        "reddit": "reddit.com",
        "twitter": "x.com",
        "medium": "medium.com",
        "substack": "substack.com",
        "guokr": "guokr.com",
        "woshipm": "woshipm.com",
        "douban": "douban.com",
        "cls": "cls.cn",
        "wallstreetcn": "wallstreetcn.com",
        "thepaper": "thepaper.cn",
        "ptt": "ptt.cc",
        "note": "note.com",
        "velog": "velog.io",
        "weibo": "weibo.com",
        "xiaohongshu": "xiaohongshu.com",
        "arxiv": "arxiv.org",
        "hackernews": "news.ycombinator.com",
        "producthunt": "producthunt.com",
        "huggingface": "huggingface.co",
        "mastodon": "mastodon.social",
        "bsky": "bsky.app"
    ]

    private static let blockedRssHubNamespaces: Set<String> = [
        "api",
        "__internal",
        "internal",
        "healthz",
        "metrics",
        "robots.txt",
        "favicon.ico"
    ]

    /// Returns `true` when `raw` starts with the `rsshub://` scheme (case-insensitive).
    public static func isRssHubScheme(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix("rsshub://")
    }

    /// Strictly parses and validates an `rsshub://<namespace>/<path>` URL.
    ///
    /// Rules (mirroring Edge `infra/workers/rsshub-route.ts` and Django `backend/apps/ingestion/feed_url.py`):
    /// - Namespace: `^[a-z0-9][a-z0-9_-]{0,48}$` (case-insensitive on input, normalized lowercase).
    /// - Path: 1..512 non-whitespace chars, no `#`, `<`, `>`, or control chars, no `//`, no `.` or `..` segments.
    /// - Blocks admin/internal namespaces (`api`, `__internal`, `internal`, `healthz`, `metrics`, `robots.txt`, `favicon.ico`)
    ///   and `/__internal/...` probes in the first path segment.
    public static func parseRssHubRoute(_ raw: String) -> ParsedRssHubRoute? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("rsshub://") else { return nil }
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        guard !trimmed.contains("#"), !trimmed.contains("<"), !trimmed.contains(">"), !trimmed.contains("\\") else {
            return nil
        }

        let remainder = String(trimmed.dropFirst("rsshub://".count))
        guard let firstSlash = remainder.firstIndex(of: "/") else { return nil }

        let rawNamespace = String(remainder[..<firstSlash]).lowercased()
        let rawPathAndQuery = String(remainder[firstSlash...])

        guard isValidRssHubNamespace(rawNamespace), !blockedRssHubNamespaces.contains(rawNamespace) else {
            return nil
        }

        // Split optional query string while validating path strictly.
        let pathPart: String
        let queryPart: String?
        if let qIdx = rawPathAndQuery.firstIndex(of: "?") {
            pathPart = String(rawPathAndQuery[..<qIdx])
            let q = String(rawPathAndQuery[rawPathAndQuery.index(after: qIdx)...])
            guard !q.isEmpty else { return nil }
            queryPart = q
        } else {
            pathPart = rawPathAndQuery
            queryPart = nil
        }

        var normalizedPath = pathPart
        while normalizedPath.count > 1 && normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }

        guard normalizedPath.hasPrefix("/"),
              normalizedPath.count > 1,
              !normalizedPath.contains("//") else {
            return nil
        }

        let totalSuffixCount = (normalizedPath.count - 1) + (queryPart.map { $0.count + 1 } ?? 0)
        guard totalSuffixCount >= 1 && totalSuffixCount <= 512 else { return nil }

        let segments = normalizedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return nil }

        for segment in segments {
            let segStr = String(segment)
            if segStr.isEmpty || segStr == "." || segStr == ".." {
                return nil
            }
            guard let decoded = segStr.removingPercentEncoding else {
                return nil
            }
            if decoded == "."
                || decoded == ".."
                || decoded.contains("/")
                || decoded.contains("\\")
                || !decoded.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
                return nil
            }
        }

        let firstSegLower = String(segments[0]).lowercased()
        if firstSegLower == "__internal" {
            return nil
        }

        let suffix = queryPart.map { "\(normalizedPath)?\($0)" } ?? normalizedPath
        let canonical = "rsshub://\(rawNamespace)\(suffix)"
        let mappedDomain = rssHubNamespaceDomains[rawNamespace]
        let upstreamURL: URL? = mappedDomain.flatMap { URL(string: "https://\($0)/") }

        return ParsedRssHubRoute(
            namespace: rawNamespace,
            path: suffix,
            canonicalURL: canonical,
            siteDomain: mappedDomain,
            upstreamSiteURL: upstreamURL
        )
    }

    private static func isValidRssHubNamespace(_ ns: String) -> Bool {
        guard !ns.isEmpty, ns.count <= 49 else { return false }
        let scalars = Array(ns.unicodeScalars)
        guard let first = scalars.first, isASCIIAlphanumeric(first) else { return false }
        return scalars.allSatisfy { scalar in
            isASCIIAlphanumeric(scalar) || scalar == "-" || scalar == "_"
        }
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)
    }

    /// Validates and normalizes either an `rsshub://<namespace>/<path>` route or a public `http(s)://` URL.
    /// When `allowBareDomain` is `true`, bare website/feed inputs such as `sspai.com/feed` are promoted to `https://`.
    public static func normalizedFeedURL(_ raw: String, allowBareDomain: Bool = true) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
            return nil
        }

        if isRssHubScheme(trimmed) {
            return parseRssHubRoute(trimmed)?.canonicalURL
        }

        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            guard allowBareDomain else { return nil }
            // Reject non-HTTP schemes like `javascript:alert(1)`, `mailto:foo@bar`, `data:...`
            if let colonIdx = trimmed.firstIndex(of: ":") {
                let beforeColon = trimmed[..<colonIdx]
                // Only allow `:` if it follows a dotted host as a numeric port (e.g. `example.com:8080/feed`).
                if !beforeColon.contains(".") {
                    return nil
                }
            }
            candidate = "https://\(trimmed)"
        }

        guard let parsed = URL(string: candidate),
              let components = URLComponents(url: parsed, resolvingAgainstBaseURL: false),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsed.user == nil,
              parsed.password == nil,
              components.user == nil,
              components.password == nil,
              let host = parsed.host?.lowercased(),
              isSafePublicFeedHost(host) else {
            return nil
        }
        return parsed.absoluteString
    }

    private static func isSafePublicFeedHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return false }

        // Handle bracketed or raw IPv6 literals fail-closed.
        let unbracketed: String
        if host.hasPrefix("[") && host.hasSuffix("]") {
            unbracketed = String(host.dropFirst().dropLast())
        } else {
            unbracketed = host
        }
        if unbracketed.contains(":") {
            return isPublicIPv6Literal(unbracketed)
        }

        guard host.contains("."),
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains("..") else {
            return false
        }

        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host.hasSuffix(".localdomain")
            || host.hasSuffix(".home.arpa") {
            return false
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if let octets = parseCanonicalIPv4Octets(labels) {
            return isPublicIPv4(octets.0, octets.1, octets.2, octets.3)
        }

        // Reject shorthand, octal, hex, or malformed numeric IP literals (e.g. `127.1`, `0177.0.0.1`, `0x7f.0.0.1`).
        // Valid public DNS TLDs never begin with an ASCII digit.
        guard let tld = labels.last,
              let firstScalar = tld.unicodeScalars.first,
              !(firstScalar.value >= 48 && firstScalar.value <= 57) else {
            return false
        }

        return true
    }

    private static func parseCanonicalIPv4Octets(_ labels: [String]) -> (UInt8, UInt8, UInt8, UInt8)? {
        guard labels.count == 4 else { return nil }
        var values: [UInt8] = []
        values.reserveCapacity(4)
        for label in labels {
            guard !label.isEmpty, label.count <= 3, label.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
            if label.count > 1 && label.hasPrefix("0") {
                return nil
            }
            guard let byte = UInt8(label) else { return nil }
            values.append(byte)
        }
        return (values[0], values[1], values[2], values[3])
    }

    private static func isPublicIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        _ = d
        if a == 0 || a == 10 || a == 127 || a >= 224 {
            return false
        }
        if a == 100 && (64...127).contains(b) {
            return false
        }
        if a == 169 && b == 254 {
            return false
        }
        if a == 172 && (16...31).contains(b) {
            return false
        }
        if a == 192 && (b == 168 || (b == 0 && (c == 0 || c == 2))) {
            return false
        }
        if a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)) {
            return false
        }
        if a == 203 && b == 0 && c == 113 {
            return false
        }
        return true
    }

    private static func isPublicIPv6Literal(_ literal: String) -> Bool {
        var addr = in6_addr()
        guard literal.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return false
        }
        return withUnsafeBytes(of: &addr) { raw in
            guard raw.count == 16 else { return false }
            let b0 = raw[0]
            let b1 = raw[1]
            let b2 = raw[2]
            let b3 = raw[3]
            // Reject IPv4-mapped IPv6 (`::ffff:a.b.c.d`) unless embedded IPv4 is strictly public.
            let isIPv4Mapped = (0..<10).allSatisfy { raw[$0] == 0 } && raw[10] == 0xFF && raw[11] == 0xFF
            if isIPv4Mapped {
                return isPublicIPv4(raw[12], raw[13], raw[14], raw[15])
            }
            // Global unicast (2000::/3), excluding transition/documentation/special ranges.
            return (0x20...0x3F).contains(b0)
                && !(b0 == 0x20 && b1 == 0x02)
                && !(b0 == 0x20 && b1 == 0x01 && (b2 < 2 || (b2 == 0x0D && b3 == 0xB8)))
                && !(b0 == 0x3F && b1 == 0xFF)
        }
    }

    /// Returns `true` when `raw` is a valid `rsshub://` route or `http(s)://` feed/site URL.
    public static func isValidFeedURL(_ raw: String, allowBareDomain: Bool = false) -> Bool {
        normalizedFeedURL(raw, allowBareDomain: allowBareDomain) != nil
    }

    /// Returns `true` when search bar input looks like an `rsshub://` route, an `http(s)://` URL,
    /// or a bare domain/path (e.g. `sspai.com/feed`, `openai.com/news/rss.xml`).
    public static func looksLikeFeedOrSiteInput(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
        if isRssHubScheme(trimmed) {
            return parseRssHubRoute(trimmed) != nil
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return normalizedFeedURL(trimmed, allowBareDomain: false) != nil
        }
        guard lower.contains("."), lower.count >= 4 else { return false }
        return normalizedFeedURL(trimmed, allowBareDomain: true) != nil
    }

    /// Derives the upstream site domain for either an `rsshub://` route (e.g. `rsshub://sspai/index` -> `sspai.com`)
    /// or a standard `http(s)://` feed URL (e.g. `https://www.theverge.com/rss/index.xml` -> `theverge.com`).
    public static func siteDomain(forFeedURL raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isRssHubScheme(trimmed) {
            guard let parsed = parseRssHubRoute(trimmed) else { return nil }
            return parsed.siteDomain ?? parsed.namespace
        }
        guard let normalized = normalizedFeedURL(trimmed, allowBareDomain: true),
              let url = URL(string: normalized),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Returns the upstream HTTPS origin URL for a known `rsshub://` route (e.g. `https://sspai.com/`),
    /// or `nil` if the namespace has no mapped public web domain.
    public static func upstreamSiteURL(forRssHubRoute raw: String) -> URL? {
        parseRssHubRoute(raw)?.upstreamSiteURL
    }

    /// Returns the transport type (`.rsshub` or `.directRSS`) for a validated feed URL.
    public static func transport(forFeedURL raw: String) -> Transport {
        isRssHubScheme(raw) ? .rsshub : .directRSS
    }

    /// Substitutes `{input}` in a `PlatformRouteBuilderDTO.routeTemplate` cleanly and validates the resulting URL.
    public static func buildRouteURL(
        template: String,
        rawInput: String,
        siteDomain: String = ""
    ) -> String? {
        var cleaned = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // If the user pasted a full URL matching the platform (e.g. `https://github.com/owner/repo`
        // or `https://t.me/durov` or `https://youtube.com/@AndrejKarpathy`), extract the meaningful path.
        if cleaned.lowercased().hasPrefix("http://") || cleaned.lowercased().hasPrefix("https://"),
           let parsed = URL(string: cleaned) {
            let trimmedPath = parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !trimmedPath.isEmpty {
                cleaned = trimmedPath
            } else if let host = parsed.host?.lowercased(), host.hasSuffix(".substack.com") {
                cleaned = String(host.dropLast(".substack.com".count))
            }
        }

        // Normalize platform-specific input quirks
        if template.contains("youtube/user/{input}") {
            if cleaned.lowercased().hasPrefix("user/") {
                cleaned = String(cleaned.dropFirst("user/".count))
            }
            if !cleaned.hasPrefix("@") {
                cleaned = "@\(cleaned)"
            }
        } else if template.contains("telegram/channel/{input}") {
            if cleaned.hasPrefix("@") {
                cleaned.removeFirst()
            }
        } else if template.contains("reddit/subreddit/{input}") {
            if cleaned.lowercased().hasPrefix("r/") {
                cleaned = String(cleaned.dropFirst(2))
            }
        } else if template.contains("{input}.substack.com") {
            if cleaned.lowercased().hasSuffix(".substack.com") {
                cleaned = String(cleaned.dropLast(".substack.com".count))
            }
        }

        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleaned.isEmpty, !cleaned.contains(where: \.isWhitespace) else { return nil }

        let built = template.replacingOccurrences(of: "{input}", with: cleaned)
        return normalizedFeedURL(built, allowBareDomain: false)
    }
}

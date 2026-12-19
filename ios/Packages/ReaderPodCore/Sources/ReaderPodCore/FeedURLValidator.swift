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
    /// Used to derive canonical HTTPS `site_url` / favicon domains for `rsshub://` routes.
    private static let rssHubNamespaceDomains: [String: String] = [
        "sspai": "sspai.com",
        "github": "github.com",
        "youtube": "youtube.com",
        "telegram": "t.me",
        "bilibili": "bilibili.com",
        "zhihu": "zhihu.com",
        "36kr": "36kr.com",
        "v2ex": "v2ex.com",
        "nasa": "nasa.gov",
        "ithome": "ithome.com",
        "juejin": "juejin.cn",
        "weibo": "weibo.com",
        "douban": "douban.com",
        "xiaohongshu": "xiaohongshu.com",
        "reddit": "reddit.com",
        "hackernews": "news.ycombinator.com",
        "arxiv": "arxiv.org",
        "substack": "substack.com",
        "medium": "medium.com",
        "twitter": "x.com",
        "x": "x.com",
        "producthunt": "producthunt.com",
        "lobsters": "lobste.rs",
        "zenn": "zenn.dev",
        "qiita": "qiita.com",
        "hatena": "b.hatena.ne.jp",
        "geeknews": "news.hada.io",
        "gcores": "gcores.com",
        "ifanr": "ifanr.com",
        "infoq": "infoq.cn",
        "jiqizhixin": "jiqizhixin.com",
        "qbitai": "qbitai.com",
        "ruanyifeng": "ruanyifeng.com",
        "tieba": "tieba.baidu.com",
        "wechat": "mp.weixin.qq.com",
        "mp": "mp.weixin.qq.com",
        "dockerhub": "hub.docker.com",
        "npm": "npmjs.com",
        "pypi": "pypi.org",
        "huggingface": "huggingface.co",
        "mastodon": "mastodon.social",
        "bluesky": "bsky.app",
        "twitch": "twitch.tv",
        "podcasts": "podcasts.apple.com",
        "apple": "apple.com"
    ]

    private static let blockedRssHubNamespaces: Set<String> = [
        "api",
        "__internal",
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
    /// Rules (mirroring Edge `infra/workers/rsshub-route.ts`):
    /// - Namespace: `^[a-z0-9][a-z0-9_-]{0,48}$` (case-insensitive on input, normalized lowercase).
    /// - Path: 1..512 non-whitespace chars, no `#`, `<`, `>`, or control chars, no `//`, no `.` or `..` segments.
    /// - Blocks admin/internal routes (`api`, `__internal`, `/api/...`, `/__internal/...`).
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
            queryPart = q.isEmpty ? nil : q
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
            let lowerSeg = segStr.lowercased()
            if lowerSeg.contains("..") || lowerSeg == "__internal" {
                return nil
            }
            // Reject percent-encoded traversal or slashes (%2e, %2f, %5c)
            if lowerSeg.contains("%2e") || lowerSeg.contains("%2f") || lowerSeg.contains("%5c") {
                return nil
            }
        }

        let firstSegLower = String(segments[0]).lowercased()
        if firstSegLower == "api" || firstSegLower == "__internal" {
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
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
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
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased(),
              !host.isEmpty,
              host.contains("."),
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains("..") else {
            return nil
        }
        return parsed.absoluteString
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

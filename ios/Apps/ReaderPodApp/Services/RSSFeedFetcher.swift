import Foundation
import OSLog
import ReaderPodCore

// MARK: - RSS / Atom Feed Models

public struct RSSFeedBlock: Sendable, Hashable {
    public let blockType: String
    public let level: Int?
    public let plainText: String
    public let mediaRef: String?
    public let richSpans: [RichSpan]?
    public let tableData: MarkdownTableData?

    public init(
        blockType: String,
        level: Int? = nil,
        plainText: String,
        mediaRef: String? = nil,
        richSpans: [RichSpan]? = nil,
        tableData: MarkdownTableData? = nil
    ) {
        self.blockType = blockType
        self.level = level
        self.plainText = plainText
        self.mediaRef = mediaRef
        self.richSpans = richSpans
        self.tableData = blockType == "table" ? tableData : nil
    }
}

public struct RSSFeedEntry: Sendable, Hashable {
    public let title: String
    public let link: String
    public let summary: String
    public let summaryRichSpans: [RichSpan]
    public let paragraphs: [String]
    public let blocks: [RSSFeedBlock]
    public let author: String?
    public let publishedAt: Date?
    public let coverImageURL: String?
    public let bodyCompleteness: BodyCompleteness
    public let contentVersion: Int

    public init(
        title: String,
        link: String,
        summary: String,
        summaryRichSpans: [RichSpan]? = nil,
        paragraphs: [String],
        blocks: [RSSFeedBlock] = [],
        author: String?,
        publishedAt: Date?,
        coverImageURL: String? = nil,
        bodyCompleteness: BodyCompleteness = .unknown,
        contentVersion: Int = 1
    ) {
        self.title = title
        self.link = link
        self.summary = summary
        self.summaryRichSpans = bodyCompleteness == .summaryOnly
            ? ReaderInlineLinks.webLinks(in: summary, spans: summaryRichSpans) : []
        self.paragraphs = paragraphs
        self.blocks = blocks
        self.author = author
        self.publishedAt = publishedAt
        self.coverImageURL = coverImageURL
        self.bodyCompleteness = bodyCompleteness
        self.contentVersion = max(1, contentVersion)
    }

    /// Converts verified full RSS/Atom blocks into canonical `ContentBlock` values for the Reader.
    /// Summary-only / partial / empty entries return `[]` so Reader never mistakes a summary for a full article.
    public func contentBlocks(idPrefix: String) -> [ContentBlock] {
        guard bodyCompleteness == .full else { return [] }
        if !blocks.isEmpty {
            return blocks.enumerated().map { offset, block in
                ContentBlock(
                    locatorID: "\(idPrefix)-b-\(offset)",
                    position: offset,
                    blockType: block.blockType,
                    level: block.level,
                    plainText: block.plainText,
                    mediaRef: block.mediaRef,
                    richSpans: block.richSpans,
                    tableData: block.tableData
                )
            }
        }
        return paragraphs.enumerated().map { offset, text in
            ContentBlock(
                locatorID: "\(idPrefix)-p-\(offset)",
                position: offset,
                blockType: "paragraph",
                plainText: text
            )
        }
    }
}

public struct ParsedRSSFeed: Sendable {
    public let feedTitle: String?
    public let siteURL: String?
    public let entries: [RSSFeedEntry]
    public let etag: String?
    public let lastModified: String?
    public let notModified: Bool
    public let requestID: String?
    public let parserPath: String

    public init(
        feedTitle: String?,
        siteURL: String?,
        entries: [RSSFeedEntry],
        etag: String? = nil,
        lastModified: String? = nil,
        notModified: Bool = false,
        requestID: String? = nil,
        parserPath: String = "local_fallback"
    ) {
        self.feedTitle = feedTitle
        self.siteURL = siteURL
        self.entries = entries
        self.etag = etag
        self.lastModified = lastModified
        self.notModified = notModified
        self.requestID = requestID
        self.parserPath = parserPath
    }
}

public enum RSSFeedFetcherError: Error, LocalizedError, Sendable {
    case invalidURL
    case httpError(Int)
    case parseFailed(String)
    case categorized(
        category: FeedRefreshErrorCategory,
        upstreamStatus: Int?,
        retryAfterSeconds: Int?,
        requestID: String?
    )

    public var errorCategory: FeedRefreshErrorCategory {
        switch self {
        case .invalidURL:
            return .invalidURL
        case .httpError(let status):
            return FeedRefreshErrorCategory.fromHTTPStatus(status)
        case .parseFailed:
            return .parseFailed
        case .categorized(let category, _, _, _):
            return category
        }
    }

    public var upstreamStatus: Int? {
        switch self {
        case .httpError(let status):
            return status
        case .categorized(_, let status, _, _):
            return status
        case .invalidURL, .parseFailed:
            return nil
        }
    }

    public var retryAfterSeconds: Int? {
        if case .categorized(_, _, let retryAfter, _) = self {
            return retryAfter
        }
        return nil
    }

    public var requestID: String? {
        if case .categorized(_, _, _, let reqID) = self {
            return reqID
        }
        return nil
    }

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid RSS or Atom feed URL."
        case .httpError(let status):
            return "Feed returned HTTP \(status)."
        case .parseFailed(let detail):
            return "Could not parse feed XML: \(detail)"
        case .categorized(let category, _, _, _):
            return category.feedUserFacingMessage ?? "Feed refresh failed."
        }
    }
}

// MARK: - Live Native RSS 2.0 & Atom XML Fetcher

public final class RSSFeedFetcher: Sendable {
    public static let shared = RSSFeedFetcher()
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "RSSFeedFetcher")
    private static let userAgent = "ReaderPod/1.0 (+https://getreaderpod.app)"

    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = ResilientHTTPClient.shared) {
        self.transport = transport
    }

    public func fetchFeed(from urlString: String, maxEntries: Int = 15) async throws -> ParsedRSSFeed {
        if self === Self.shared {
            let result = try await EdgeCanonicalFeedClient.shared.fetchCanonicalFeed(
                from: urlString,
                maxEntries: maxEntries,
                discover: false
            )
            return result.feed
        }
        return try await fetchFeedDirectly(from: urlString, maxEntries: maxEntries)
    }

    internal func fetchFeedDirectly(from urlString: String, maxEntries: Int = 15) async throws -> ParsedRSSFeed {
        let url = try validatedHTTPURL(from: urlString)
        let (data, finalURL) = try await fetchFeedData(from: url, timeout: 15)
        return try parse(data: data, baseURL: finalURL, maxEntries: maxEntries)
    }

    private static func isOfflineOrTimeoutError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .dataNotAllowed, .internationalRoamingOff, .cancelled:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// Fetches a feed via Edge canonical `POST /v1/feeds/fetch` (reusing `feedsmith_v1` SSOT),
    /// falling back cleanly to local direct XML/discovery parsing only if Edge is unavailable.
    public func fetchFeedWithDiscovery(
        from urlString: String,
        maxEntries: Int = 15
    ) async throws -> (feed: ParsedRSSFeed, resolvedFeedURL: URL) {
        if self === Self.shared {
            let result = try await EdgeCanonicalFeedClient.shared.fetchCanonicalFeed(
                from: urlString,
                maxEntries: maxEntries,
                discover: true
            )
            return (result.feed, result.resolvedFeedURL)
        }
        return try await fetchFeedDirectlyWithDiscovery(from: urlString, maxEntries: maxEntries)
    }

    internal func fetchFeedDirectlyWithDiscovery(
        from urlString: String,
        maxEntries: Int = 15
    ) async throws -> (feed: ParsedRSSFeed, resolvedFeedURL: URL) {
        let url = try validatedHTTPURL(from: urlString)

        var initialHTML: String?
        var resolvedPageURL: URL = url

        do {
            let (data, finalURL) = try await fetchFeedData(from: url, timeout: 15)
            resolvedPageURL = finalURL
            if Self.looksLikeXMLFeed(data),
               let parsed = try? parse(data: data, baseURL: finalURL, maxEntries: maxEntries),
               !parsed.entries.isEmpty || parsed.feedTitle != nil {
                return (parsed, finalURL)
            }
            initialHTML = Self.decodeHTMLString(from: data)
        } catch {
            if Self.isOfflineOrTimeoutError(error) {
                throw error
            }
            Self.logger.debug("Direct feed fetch failed for \(url.absoluteString, privacy: .private): \(error.localizedDescription, privacy: .private)")
        }

        if let discovered = try await discoverFeedURL(from: resolvedPageURL, prefetchedHTML: initialHTML, throwOnOffline: true) {
            let parsed = try await fetchFeedDirectly(from: discovered.absoluteString, maxEntries: maxEntries)
            return (parsed, discovered)
        }

        throw RSSFeedFetcherError.parseFailed("No RSS or Atom feed found for this site.")
    }

    /// Discovers a valid RSS or Atom feed URL from a website URL by inspecting HTML
    /// `<link rel="alternate" type="application/rss+xml|application/atom+xml">` tags,
    /// feed hyperlinks, and common `/feed`, `/rss.xml`, `/atom.xml` path fallbacks.
    public func discoverFeedURL(from pageURL: URL) async -> URL? {
        try? await discoverFeedURL(from: pageURL, prefetchedHTML: nil, throwOnOffline: false)
    }

    private func discoverFeedURL(from pageURL: URL, prefetchedHTML: String?, throwOnOffline: Bool) async throws -> URL? {
        guard let scheme = pageURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              pageURL.host != nil else {
            return nil
        }

        var html = prefetchedHTML
        var effectivePageURL = pageURL

        if html == nil {
            var request = URLRequest(url: pageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(
                "text/html, application/xhtml+xml, application/rss+xml, application/atom+xml, application/xml;q=0.9, */*;q=0.8",
                forHTTPHeaderField: "Accept"
            )
            do {
                let (data, response) = try await transport.data(for: request)
                let finalURL = (response as? HTTPURLResponse)?.url ?? pageURL
                effectivePageURL = finalURL
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    if Self.looksLikeXMLFeed(data),
                       let parsed = try? parse(data: data, baseURL: finalURL, maxEntries: 1),
                       !parsed.entries.isEmpty || parsed.feedTitle != nil {
                        return finalURL
                    }
                    html = Self.decodeHTMLString(from: data)
                }
            } catch {
                if Self.isOfflineOrTimeoutError(error) {
                    if throwOnOffline { throw error }
                    return nil
                }
                Self.logger.debug("HTML fetch failed during feed discovery for \(pageURL.absoluteString, privacy: .private): \(error.localizedDescription, privacy: .private)")
            }
        }

        var candidates: [URL] = []
        var seen = Set<String>()

        func appendCandidate(_ candidate: URL) {
            let key = candidate.absoluteString.lowercased()
            if seen.insert(key).inserted {
                candidates.append(candidate)
            }
        }

        if let html {
            for discovered in Self.extractAlternateFeedURLs(fromHTML: html, baseURL: effectivePageURL) {
                appendCandidate(discovered)
            }
        }

        for fallback in Self.commonFeedFallbackURLs(for: effectivePageURL) {
            appendCandidate(fallback)
        }

        for candidate in candidates.prefix(10) {
            if let verifiedURL = try await verifyFeedCandidate(candidate, throwOnOffline: throwOnOffline) {
                return verifiedURL
            }
        }

        return nil
    }

    private func verifyFeedCandidate(_ candidate: URL, throwOnOffline: Bool) async throws -> URL? {
        do {
            let (data, finalURL) = try await fetchFeedData(from: candidate, timeout: 8)
            guard Self.looksLikeXMLFeed(data) else { return nil }
            let parsed = try parse(data: data, baseURL: finalURL, maxEntries: 1)
            guard !parsed.entries.isEmpty || parsed.feedTitle != nil else { return nil }
            return finalURL
        } catch {
            if Self.isOfflineOrTimeoutError(error) {
                if throwOnOffline { throw error }
                return nil
            }
            Self.logger.debug("Feed candidate probe rejected \(candidate.absoluteString, privacy: .private): \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    private func validatedHTTPURL(from urlString: String) throws -> URL {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw RSSFeedFetcherError.invalidURL
        }
        return url
    }

    private func fetchFeedData(from url: URL, timeout: TimeInterval) async throws -> (Data, URL) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(
            "application/atom+xml, application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.8",
            forHTTPHeaderField: "Accept"
        )

        let (data, response) = try await transport.data(for: request)
        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                throw RSSFeedFetcherError.httpError(http.statusCode)
            }
            return (data, http.url ?? url)
        }
        return (data, url)
    }

    public func parse(data: Data, baseURL: URL? = nil, maxEntries: Int = 15) throws -> ParsedRSSFeed {
        let parseLimit = max(maxEntries * 3, 60)
        let delegate = FeedXMLParserDelegate(baseURL: baseURL, maxEntries: parseLimit)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        let ok = parser.parse()
        if !ok && delegate.entries.isEmpty {
            let reason = parser.parserError?.localizedDescription ?? "Malformed XML"
            throw RSSFeedFetcherError.parseFailed(reason)
        }
        if !delegate.recognizedFeedRoot && delegate.entries.isEmpty {
            throw RSSFeedFetcherError.parseFailed("Document is not an RSS or Atom feed")
        }
        let sortedEntries = Array(
            delegate.entries
                .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
                .prefix(maxEntries)
        )
        return ParsedRSSFeed(
            feedTitle: delegate.feedTitle,
            siteURL: delegate.siteURL,
            entries: sortedEntries
        )
    }

    // MARK: - Feed Auto-Discovery Helpers

    private static func decodeHTMLString(from data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func looksLikeXMLFeed(_ data: Data) -> Bool {
        let sampleData = data.prefix(2048)
        guard let prefix = decodeHTMLString(from: sampleData)?.lowercased() else { return false }
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html") {
            return false
        }
        return trimmed.contains("<rss")
            || trimmed.contains("<feed")
            || trimmed.contains("<rdf:rdf")
            || trimmed.contains("<channel")
            || (trimmed.hasPrefix("<?xml") && !trimmed.contains("<html"))
    }

    static func extractAlternateFeedURLs(fromHTML html: String, baseURL: URL) -> [URL] {
        let headScope = String(html.prefix(131_072))
        var primary: [URL] = []
        var secondary: [URL] = []

        for match in headScope.matches(of: /<link\b[^>]*>/.ignoresCase()) {
            let tag = String(match.output)
            let relTokens = extractHTMLAttribute("rel", from: tag)?
                .lowercased()
                .split(whereSeparator: \.isWhitespace)
            guard relTokens?.contains("alternate") == true else { continue }
            guard let type = extractHTMLAttribute("type", from: tag)?.lowercased(),
                  type.contains("application/rss+xml") || type.contains("application/atom+xml") else {
                continue
            }
            guard let rawHref = extractHTMLAttribute("href", from: tag),
                  let resolved = resolveHTTPURL(rawHref, relativeTo: baseURL) else {
                continue
            }
            let lowerURL = resolved.absoluteString.lowercased()
            let titleAttr = extractHTMLAttribute("title", from: tag)?.lowercased() ?? ""
            if lowerURL.contains("/comments/") || titleAttr.contains("comments") {
                secondary.append(resolved)
            } else {
                primary.append(resolved)
            }
        }

        // Also inspect <a> links that explicitly point to RSS/Atom XML feeds (e.g. minimal blogs).
        let anchorScope = String(html.prefix(131_072))
        for match in anchorScope.matches(of: /<a\b[^>]*>/.ignoresCase()) {
            let tag = String(match.output)
            guard let rawHref = extractHTMLAttribute("href", from: tag),
                  let resolved = resolveHTTPURL(rawHref, relativeTo: baseURL) else {
                continue
            }
            let path = resolved.path.lowercased()
            let isExplicitFeedFile = path.hasSuffix(".rss")
                || path.hasSuffix(".atom")
                || path.hasSuffix("/rss.xml")
                || path.hasSuffix("/atom.xml")
                || path.hasSuffix("/feed.xml")
                || path.hasSuffix("/index.xml")
                || path == "/feed"
                || path == "/feed/"
                || path == "/rss"
                || path == "/rss/"
            if isExplicitFeedFile && !path.contains("/comments/") {
                secondary.append(resolved)
            }
        }

        var unique: [URL] = []
        var seen = Set<String>()
        for url in primary + secondary {
            let key = url.absoluteString.lowercased()
            if seen.insert(key).inserted {
                unique.append(url)
            }
        }
        return unique
    }

    private static func commonFeedFallbackURLs(for pageURL: URL) -> [URL] {
        var urls: [URL] = []
        var seen = Set<String>()

        func appendPath(_ raw: String, relativeTo base: URL) {
            if let resolved = URL(string: raw, relativeTo: base)?.absoluteURL {
                let key = resolved.absoluteString.lowercased()
                if seen.insert(key).inserted {
                    urls.append(resolved)
                }
            }
        }

        // Subpath-scoped fallbacks (e.g. example.com/blog -> example.com/blog/feed).
        let trimmedPath = pageURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !trimmedPath.isEmpty && !trimmedPath.contains(".") {
            var subpathComps = URLComponents(url: pageURL, resolvingAgainstBaseURL: false)
            subpathComps?.query = nil
            subpathComps?.fragment = nil
            subpathComps?.path = "/\(trimmedPath)/"
            if let subpathBase = subpathComps?.url {
                for suffix in ["feed", "rss.xml", "atom.xml"] {
                    appendPath(suffix, relativeTo: subpathBase)
                }
            }
        }

        // Origin-level fallbacks.
        var originComps = URLComponents()
        originComps.scheme = pageURL.scheme
        originComps.host = pageURL.host
        originComps.port = pageURL.port
        originComps.path = "/"
        if let origin = originComps.url {
            for suffix in ["feed", "feed/", "rss.xml", "atom.xml", "rss", "index.xml", "feed.xml"] {
                appendPath(suffix, relativeTo: origin)
            }
        }

        return urls
    }

    static func extractHTMLAttribute(_ attribute: String, from tag: String) -> String? {
        let escaped = RegexPatternEscape.escape(attribute)
        let doubleQuoted = try? Regex(#"\b\#(escaped)\s*=\s*"([^"]*)""#).ignoresCase()
        if let doubleQuoted, let match = tag.firstMatch(of: doubleQuoted), match.count > 1,
           let range = match[1].range {
            return RSSHTMLContentParser.decodeHTMLEntities(String(tag[range]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let singleQuoted = try? Regex(#"\b\#(escaped)\s*=\s*'([^']*)'"#).ignoresCase()
        if let singleQuoted, let match = tag.firstMatch(of: singleQuoted), match.count > 1,
           let range = match[1].range {
            return RSSHTMLContentParser.decodeHTMLEntities(String(tag[range]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let unquoted = try? Regex(#"\b\#(escaped)\s*=\s*([^\s"'=<>`]+)"#).ignoresCase()
        if let unquoted, let match = tag.firstMatch(of: unquoted), match.count > 1,
           let range = match[1].range {
            return RSSHTMLContentParser.decodeHTMLEntities(String(tag[range]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    static func resolveHTTPURL(_ raw: String, relativeTo baseURL: URL?) -> URL? {
        let cleaned = RSSHTMLContentParser.decodeHTMLEntities(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              !cleaned.lowercased().hasPrefix("data:"),
              !cleaned.lowercased().hasPrefix("javascript:"),
              !cleaned.hasPrefix("#") else {
            return nil
        }
        let candidate: URL?
        if cleaned.hasPrefix("//"), let scheme = baseURL?.scheme {
            candidate = URL(string: "\(scheme):\(cleaned)")
        } else if let direct = URL(string: cleaned), direct.scheme != nil {
            candidate = direct
        } else if let baseURL {
            candidate = URL(string: cleaned, relativeTo: baseURL)?.absoluteURL
        } else {
            candidate = nil
        }
        guard let url = candidate,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }
}

private enum RegexPatternEscape {
    static func escape(_ literal: String) -> String {
        let special = Set("\\.^$*+?()[]{}|")
        var result = ""
        result.reserveCapacity(literal.count)
        for ch in literal {
            if special.contains(ch) {
                result.append("\\")
            }
            result.append(ch)
        }
        return result
    }
}

// MARK: - Rich HTML-to-Block Extractor (Preserves Headings, Blockquotes, Lists, Code & Images up to 200 Blocks)

enum RSSHTMLContentParser {
    static let maxBlocks = 200

    private enum StructuralKind {
        case code
        case table
        case heading(Int)
        case blockquote
        case figure
        case listItem
        case paragraph
        case image
        case divider
    }

    private struct StructuralMatch {
        let range: Range<String.Index>
        let kind: StructuralKind
        let innerHTML: String
        let fullTag: String
    }

    static func extractBlocks(fromHTML html: String, baseURL: URL?) -> [RSSFeedBlock] {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        var working = html
        // Remove comments and non-content elements.
        working = working.replacing(/<!--.*?-->/.dotMatchesNewlines(), with: "")
        working = working.replacing(#/<(script|style|noscript|svg|iframe)[^>]*>.*?</\1>/#.ignoresCase().dotMatchesNewlines(), with: "")

        let matches = collectTopLevelStructuralMatches(in: working)
        var blocks: [RSSFeedBlock] = []
        var seenImageURLs = Set<String>()
        var cursor = working.startIndex

        for match in matches {
            if blocks.count >= maxBlocks { break }

            if cursor < match.range.lowerBound {
                let gap = String(working[cursor..<match.range.lowerBound])
                appendPlainTextFallbackBlocks(from: gap, into: &blocks, baseURL: baseURL, seenImages: &seenImageURLs)
            }

            appendBlocks(for: match, into: &blocks, baseURL: baseURL, seenImages: &seenImageURLs)
            cursor = match.range.upperBound
        }

        if blocks.count < maxBlocks && cursor < working.endIndex {
            let tail = String(working[cursor..<working.endIndex])
            appendPlainTextFallbackBlocks(from: tail, into: &blocks, baseURL: baseURL, seenImages: &seenImageURLs)
        }

        if blocks.isEmpty {
            let plain = collapseWhitespace(decodeHTMLEntities(stripAllTags(working)))
            if !plain.isEmpty {
                blocks.append(RSSFeedBlock(blockType: "paragraph", plainText: plain))
            }
        }

        return Array(blocks.prefix(maxBlocks))
    }

    private static func collectTopLevelStructuralMatches(in html: String) -> [StructuralMatch] {
        var candidates: [StructuralMatch] = []

        // Use this same outer block scanner as for code/figures. Only the
        // inert DOM -> Markdown -> GFM parser decides cell structure and links.
        // Complex layouts, figures and embeds stay with the text/media fallback.
        for m in html.matches(of: #/<table\b([^>]*)>(.*?)</table>/#.ignoresCase().dotMatchesNewlines()) {
            let inside = m.output.2
            guard inside.utf8.count <= 250_000,
                  inside.firstMatch(of: #/<(?:img|picture|figure|table|caption|audio|video|object|embed)\b|\b(?:rowspan|colspan)\s*=/#.ignoresCase()) == nil else { continue }
            candidates.append(StructuralMatch(range: m.range, kind: .table, innerHTML: String(inside), fullTag: String(m.output.0)))
        }
        for m in html.matches(of: #/<pre\b[^>]*>(.*?)</pre>/#.ignoresCase().dotMatchesNewlines()) {
            candidates.append(StructuralMatch(range: m.range, kind: .code, innerHTML: String(m.output.1), fullTag: String(m.output.0)))
        }
        for m in html.matches(of: #/<h([1-6])\b[^>]*>(.*?)</h\1>/#.ignoresCase().dotMatchesNewlines()) {
            let lvl = min(max(Int(m.output.1) ?? 2, 1), 4)
            candidates.append(StructuralMatch(range: m.range, kind: .heading(lvl), innerHTML: String(m.output.2), fullTag: String(m.output.0)))
        }
        for m in html.matches(of: #/<blockquote\b[^>]*>(.*?)</blockquote>/#.ignoresCase().dotMatchesNewlines()) {
            candidates.append(StructuralMatch(range: m.range, kind: .blockquote, innerHTML: String(m.output.1), fullTag: String(m.output.0)))
        }
        for m in html.matches(of: #/<figure\b[^>]*>(.*?)</figure>/#.ignoresCase().dotMatchesNewlines()) {
            candidates.append(StructuralMatch(range: m.range, kind: .figure, innerHTML: String(m.output.1), fullTag: String(m.output.0)))
        }
        for m in html.matches(of: #/<li\b[^>]*>(.*?)</li>/#.ignoresCase().dotMatchesNewlines()) {
            candidates.append(StructuralMatch(range: m.range, kind: .listItem, innerHTML: String(m.output.1), fullTag: String(m.output.0)))
        }
        for m in html.matches(of: #/<p\b[^>]*>(.*?)</p>/#.ignoresCase().dotMatchesNewlines()) {
            candidates.append(StructuralMatch(range: m.range, kind: .paragraph, innerHTML: String(m.output.1), fullTag: String(m.output.0)))
        }
        for m in html.matches(of: /<img\b[^>]*>/.ignoresCase()) {
            candidates.append(StructuralMatch(range: m.range, kind: .image, innerHTML: "", fullTag: String(m.output)))
        }
        for m in html.matches(of: /<hr\b[^>]*\/?>/.ignoresCase()) {
            candidates.append(StructuralMatch(range: m.range, kind: .divider, innerHTML: "", fullTag: String(m.output)))
        }

        // Sort by start offset ascending; on ties prefer the outer/larger container match.
        candidates.sort { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound < rhs.range.lowerBound
            }
            return lhs.range.upperBound > rhs.range.upperBound
        }

        // Keep only non-overlapping top-level matches in document order.
        var topLevel: [StructuralMatch] = []
        var lastUpper = html.startIndex
        for candidate in candidates where candidate.range.lowerBound >= lastUpper {
            topLevel.append(candidate)
            lastUpper = candidate.range.upperBound
        }
        return topLevel
    }

    private static func appendBlocks(
        for match: StructuralMatch,
        into blocks: inout [RSSFeedBlock],
        baseURL: URL?,
        seenImages: inout Set<String>
    ) {
        guard blocks.count < maxBlocks else { return }

        func linked(_ type: String, _ text: String, in fragment: String, level: Int? = nil) -> RSSFeedBlock {
            let links = ReaderInlineLinks.inHTML(
                fragment, baseURL: baseURL, plainText: text, decode: decodeHTMLEntities, render: cleanInlineText
            )
            return RSSFeedBlock(blockType: type, level: level, plainText: text, richSpans: links)
        }

        switch match.kind {
        case .table:
            if let conversion = try? LocalHTMLSwiftSoupAdapter.projectHTMLToMarkdown(match.fullTag),
               let projected = MarkdownBlockProjector.project(markdown: conversion.markdown).blocks.first,
               projected.blockType == "table", let table = projected.tableData {
                blocks.append(RSSFeedBlock(
                    blockType: "table", plainText: projected.plainText, tableData: table
                ))
            } else {
                let text = cleanInlineText(match.innerHTML)
                if !text.isEmpty { blocks.append(linked("paragraph", text, in: match.innerHTML)) }
            }

        case .code:
            var raw = match.innerHTML
            raw = raw.replacing(#/<br\s*/?>/#.ignoresCase(), with: "\n")
            raw = raw.replacing(/<[^>]+>/, with: "")
            let decoded = decodeHTMLEntities(raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !decoded.isEmpty {
                blocks.append(RSSFeedBlock(blockType: "code", plainText: decoded))
            }

        case .heading(let level):
            let text = cleanInlineText(match.innerHTML)
            if !text.isEmpty {
                blocks.append(linked("heading", text, in: match.innerHTML, level: level))
            }

        case .blockquote:
            let quoteHTML = match.innerHTML.replacing(#/</?(p|div|br)[^>]*>/#.ignoresCase(), with: "\n\n")
            let chunks = quoteHTML.components(separatedBy: "\n\n")
            for chunk in chunks {
                guard blocks.count < maxBlocks else { break }
                let text = cleanInlineText(chunk)
                if text.count >= 2 {
                    blocks.append(linked("blockquote", text, in: chunk))
                }
            }

        case .figure:
            let caption: String = {
                if let capMatch = match.innerHTML.firstMatch(of: #/<figcaption\b[^>]*>(.*?)</figcaption>/#.ignoresCase().dotMatchesNewlines()) {
                    return cleanInlineText(String(capMatch.output.1))
                }
                return ""
            }()
            var emittedImage = false
            for imgMatch in match.innerHTML.matches(of: /<img\b[^>]*>/.ignoresCase()) {
                guard blocks.count < maxBlocks else { break }
                if let imgBlock = makeImageBlock(
                    fromImgTag: String(imgMatch.output),
                    captionOverride: caption,
                    baseURL: baseURL,
                    seenImages: &seenImages
                ) {
                    blocks.append(imgBlock)
                    emittedImage = true
                }
            }
            if !emittedImage {
                let withoutCaption = match.innerHTML.replacing(
                    #/<figcaption\b[^>]*>.*?</figcaption>/#.ignoresCase().dotMatchesNewlines(),
                    with: ""
                )
                let innerMatches = collectTopLevelStructuralMatches(in: withoutCaption)
                let beforeCount = blocks.count
                for inner in innerMatches where blocks.count < maxBlocks {
                    if case .figure = inner.kind { continue }
                    appendBlocks(for: inner, into: &blocks, baseURL: baseURL, seenImages: &seenImages)
                }
                if blocks.count == beforeCount {
                    let fallbackText = cleanInlineText(withoutCaption)
                    if fallbackText.count >= 2 && blocks.count < maxBlocks {
                        blocks.append(RSSFeedBlock(blockType: "paragraph", plainText: fallbackText))
                    }
                }
                if !caption.isEmpty && blocks.count < maxBlocks {
                    blocks.append(RSSFeedBlock(blockType: "paragraph", plainText: caption))
                }
            }

        case .listItem:
            let text = cleanInlineText(match.innerHTML)
            let candidate = linked("list_item", text, in: match.innerHTML)
            if text.count >= 2 || candidate.richSpans != nil {
                blocks.append(candidate)
            }

        case .paragraph:
            for imgMatch in match.innerHTML.matches(of: /<img\b[^>]*>/.ignoresCase()) {
                guard blocks.count < maxBlocks else { break }
                if let imgBlock = makeImageBlock(
                    fromImgTag: String(imgMatch.output),
                    captionOverride: nil,
                    baseURL: baseURL,
                    seenImages: &seenImages
                ) {
                    blocks.append(imgBlock)
                }
            }
            guard blocks.count < maxBlocks else { return }
            let withoutImgs = match.innerHTML.replacing(/<img\b[^>]*>/.ignoresCase(), with: " ")
            let text = cleanInlineText(withoutImgs)
            let candidate = linked("paragraph", text, in: withoutImgs)
            if text.count >= 2 || candidate.richSpans != nil {
                blocks.append(candidate)
            }

        case .image:
            if let imgBlock = makeImageBlock(
                fromImgTag: match.fullTag,
                captionOverride: nil,
                baseURL: baseURL,
                seenImages: &seenImages
            ) {
                blocks.append(imgBlock)
            }

        case .divider:
            if blocks.last?.blockType != "divider" && !blocks.isEmpty {
                blocks.append(RSSFeedBlock(blockType: "divider", plainText: ""))
            }
        }
    }

    private static func appendPlainTextFallbackBlocks(
        from rawFragment: String,
        into blocks: inout [RSSFeedBlock],
        baseURL: URL?,
        seenImages: inout Set<String>
    ) {
        guard blocks.count < maxBlocks else { return }
        // Check for any standalone inline <img> inside non-structural gaps (e.g. inside <div>).
        for imgMatch in rawFragment.matches(of: /<img\b[^>]*>/.ignoresCase()) {
            guard blocks.count < maxBlocks else { break }
            if let imgBlock = makeImageBlock(
                fromImgTag: String(imgMatch.output),
                captionOverride: nil,
                baseURL: baseURL,
                seenImages: &seenImages
            ) {
                blocks.append(imgBlock)
            }
        }
        let working = rawFragment.replacing(#/</?(div|br|tr|section|article)[^>]*>/#.ignoresCase(), with: "\n\n")
        for chunk in working.components(separatedBy: "\n\n") {
            guard blocks.count < maxBlocks else { break }
            let collapsed = cleanInlineText(chunk)
            guard !collapsed.isEmpty else { continue }
            let links = ReaderInlineLinks.inHTML(
                chunk, baseURL: baseURL, plainText: collapsed, decode: decodeHTMLEntities, render: cleanInlineText
            )
            // A short inline link is still content. The old text-only fallback
            // discarded the target when Atom omitted a wrapping paragraph.
            if collapsed.count >= 15 || links != nil {
                blocks.append(RSSFeedBlock(blockType: "paragraph", plainText: collapsed, richSpans: links))
            }
        }
    }

    private static func makeImageBlock(
        fromImgTag imgTag: String,
        captionOverride: String?,
        baseURL: URL?,
        seenImages: inout Set<String>
    ) -> RSSFeedBlock? {
        let responsive = RSSFeedFetcher.extractHTMLAttribute("srcset", from: imgTag)
            ?? RSSFeedFetcher.extractHTMLAttribute("data-srcset", from: imgTag)
        let rawSrc = responsive.flatMap { ReaderImageSourceSet.preferred(in: $0) }
            ?? ["data-src", "data-original", "src"].compactMap {
                RSSFeedFetcher.extractHTMLAttribute($0, from: imgTag)
            }.first(where: { !$0.isEmpty && !$0.lowercased().hasPrefix("data:") })
        guard let rawSrc,
              let resolved = RSSFeedFetcher.resolveHTTPURL(rawSrc, relativeTo: baseURL) else {
            return nil
        }

        // Filter out tracking pixels and tiny decorative icons.
        if let widthStr = RSSFeedFetcher.extractHTMLAttribute("width", from: imgTag),
           let width = Int(widthStr.replacingOccurrences(of: "px", with: "")),
           width <= 24 {
            return nil
        }
        if let heightStr = RSSFeedFetcher.extractHTMLAttribute("height", from: imgTag),
           let height = Int(heightStr.replacingOccurrences(of: "px", with: "")),
           height <= 24 {
            return nil
        }
        let lowerURL = resolved.absoluteString.lowercased()
        let blockedHints = [
            "feedburner.com",
            "doubleclick.net",
            "/track/",
            "pixel.",
            "spacer.",
            "wp-smiley",
            "gravatar.com/avatar",
            "s.w.org/images/core/emoji"
        ]
        if blockedHints.contains(where: { lowerURL.contains($0) }) {
            return nil
        }
        guard seenImages.insert(lowerURL).inserted else { return nil }

        let alt = RSSFeedFetcher.extractHTMLAttribute("alt", from: imgTag) ?? ""
        let caption: String = {
            if let captionOverride, !captionOverride.isEmpty { return captionOverride }
            return collapseWhitespace(alt)
        }()
        return RSSFeedBlock(blockType: "image", plainText: caption, mediaRef: resolved.absoluteString)
    }

    private static func cleanInlineText(_ html: String) -> String {
        let spaced = html.replacing(#/<br\s*/?>/#.ignoresCase(), with: " ")
        return collapseWhitespace(decodeHTMLEntities(stripAllTags(spaced)))
    }

    private static func stripAllTags(_ html: String) -> String {
        // Phrasing tags do not insert spaces in HTML. Preserve the exact
        // adjoining publisher text and its UTF-16 anchor positions (e.g. CJK).
        // Keep structural boundaries separate rather than joining paragraphs.
        html.replacing(
            #/</?(a|abbr|b|bdi|bdo|cite|code|del|em|i|ins|kbd|label|mark|q|s|samp|small|span|strong|sub|sup|time|u|var|wbr)\b(?:[^<>"']|"[^"]*"|'[^']*')*>/#.ignoresCase(),
            with: ""
        ).replacing(/<[^>]+>/, with: " ")
    }

    private static func collapseWhitespace(_ input: String) -> String {
        input
            .replacing(/\s+/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeHTMLEntities(_ input: String) -> String {
        var text = input
        let named: [(String, String)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " "),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&hellip;", "…"),
            ("&rsquo;", "’"),
            ("&lsquo;", "‘"),
            ("&rdquo;", "”"),
            ("&ldquo;", "“")
        ]
        for (entity, replacement) in named {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        // Decode decimal numeric entities like &#8217;
        text = text.replacing(/&#(\d+);/) { match in
            if let code = UInt32(match.output.1), let scalar = UnicodeScalar(code) {
                return String(scalar)
            }
            return String(match.output.0)
        }
        // Decode hexadecimal numeric entities like &#x2019;
        text = text.replacing(/&#[xX]([0-9a-fA-F]+);/) { match in
            if let code = UInt32(match.output.1, radix: 16), let scalar = UnicodeScalar(code) {
                return String(scalar)
            }
            return String(match.output.0)
        }
        return text
    }
}

// MARK: - XMLParserDelegate (Supports RSS 2.0 & Atom 1.0)

private final class FeedXMLParserDelegate: NSObject, XMLParserDelegate {
    private enum FeedFormat {
        case unknown
        case rss
        case atom
    }

    private let baseURL: URL?
    private let maxEntries: Int

    var feedTitle: String?
    var siteURL: String?
    var entries: [RSSFeedEntry] = []
    var recognizedFeedRoot: Bool { format != .unknown }

    private var format: FeedFormat = .unknown
    private var elementStack: [String] = []
    private var currentText: String = ""

    private var inEntry: Bool = false
    private var inAuthor: Bool = false

    private var entryTitle: String = ""
    private var entryLink: String = ""
    private var entrySummary: String = ""
    private var entrySummaryIsHTML = false
    private var entryContent: String = ""
    private var entryAuthor: String = ""
    private var entryPublishedString: String = ""
    private var entryUpdatedString: String = ""
    private var entryBestMediaURL: String = ""
    private var entryBestMediaWidth: Int = 0

    init(baseURL: URL?, maxEntries: Int) {
        self.baseURL = baseURL
        self.maxEntries = maxEntries
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = localName(elementName)
        elementStack.append(name)
        currentText = ""

        if inEntry && name == "summary" && entrySummary.isEmpty && format == .atom {
            entrySummaryIsHTML = attributeDict["type"]?.lowercased() == "html"
        }
        if format == .unknown {
            if name == "rss" || name == "rdf" || name == "channel" {
                format = .rss
            } else if name == "feed" {
                format = .atom
            }
        }

        if name == "item" || name == "entry" {
            inEntry = true
            inAuthor = false
            entryTitle = ""
            entryLink = ""
            entrySummary = ""
            entrySummaryIsHTML = false
            entryContent = ""
            entryAuthor = ""
            entryPublishedString = ""
            entryUpdatedString = ""
            entryBestMediaURL = ""
            entryBestMediaWidth = 0
            return
        }

        if inEntry && name == "author" {
            inAuthor = true
            return
        }

        // Atom <link href="..." rel="alternate"/>
        if name == "link", let href = attributeDict["href"], !href.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rel = attributeDict["rel"]?.lowercased() ?? "alternate"
            if inEntry {
                if rel == "alternate" || entryLink.isEmpty {
                    entryLink = resolveURL(href)
                }
            } else if rel == "alternate" || siteURL == nil {
                siteURL = resolveURL(href)
            }
        }

        // Capture highest-resolution <media:content>, <media:thumbnail>, or image <enclosure>
        if inEntry && (name == "content" || name == "thumbnail" || name == "enclosure") {
            let rawURL = attributeDict["url"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mime = (attributeDict["type"] ?? "").lowercased()
            let isImageMedia = name != "enclosure" || mime.hasPrefix("image/")
            if !rawURL.isEmpty && isImageMedia {
                let resolved = Self.normalizedCoverURL(resolveURL(rawURL))
                let declaredWidth = Int(attributeDict["width"] ?? "") ?? 0
                let effectiveWidth = resolved.contains("i.guim.co.uk") ? max(declaredWidth, 1200) : declaredWidth
                if entryBestMediaURL.isEmpty || effectiveWidth > entryBestMediaWidth {
                    entryBestMediaURL = resolved
                    entryBestMediaWidth = effectiveWidth
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let str = String(data: CDATABlock, encoding: .utf8) {
            currentText += str
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = localName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if inEntry {
            switch name {
            case "item", "entry":
                finalizeEntry()
                inEntry = false
                inAuthor = false
                if entries.count >= maxEntries {
                    parser.abortParsing()
                }
            case "title":
                if entryTitle.isEmpty && !trimmed.isEmpty {
                    entryTitle = RSSHTMLContentParser.decodeHTMLEntities(trimmed)
                }
            case "link":
                if entryLink.isEmpty && !trimmed.isEmpty {
                    entryLink = resolveURL(trimmed)
                }
            case "description", "summary":
                if entrySummary.isEmpty && !trimmed.isEmpty {
                    entrySummary = trimmed
                }
            case "encoded", "content":
                if entryContent.isEmpty && !trimmed.isEmpty {
                    entryContent = trimmed
                }
            case "pubdate", "published", "date":
                if entryPublishedString.isEmpty && !trimmed.isEmpty {
                    entryPublishedString = trimmed
                }
            case "updated":
                if entryUpdatedString.isEmpty && !trimmed.isEmpty {
                    entryUpdatedString = trimmed
                }
            case "author":
                if entryAuthor.isEmpty && !trimmed.isEmpty {
                    entryAuthor = Self.cleanAuthor(trimmed)
                }
                inAuthor = false
            case "creator":
                if entryAuthor.isEmpty && !trimmed.isEmpty {
                    entryAuthor = Self.cleanAuthor(trimmed)
                }
            case "name":
                if inAuthor && entryAuthor.isEmpty && !trimmed.isEmpty {
                    entryAuthor = Self.cleanAuthor(trimmed)
                }
            default:
                break
            }
        } else {
            // Feed-level metadata
            switch name {
            case "title":
                if feedTitle == nil && !trimmed.isEmpty && !elementStack.contains("image") {
                    feedTitle = RSSHTMLContentParser.decodeHTMLEntities(trimmed)
                }
            case "link":
                if siteURL == nil && !trimmed.isEmpty && !elementStack.contains("image") {
                    siteURL = resolveURL(trimmed)
                }
            default:
                break
            }
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        currentText = ""
    }

    private func finalizeEntry() {
        let cleanTitle = entryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLink = entryLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanLink.isEmpty else { return }

        let entryBaseURL = URL(string: cleanLink) ?? baseURL
        let contentBlocks = entryContent.isEmpty
            ? []
            : RSSHTMLContentParser.extractBlocks(fromHTML: entryContent, baseURL: entryBaseURL)
        let contentPlainText = contentBlocks
            .filter { $0.blockType != "image" && $0.blockType != "divider" }
            .map { $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        let preview = RSSHTMLContentParser.extractBlocks(fromHTML: entrySummary, baseURL: entryBaseURL)
            .first { $0.blockType != "image" && $0.blockType != "divider" && !$0.plainText.isEmpty }
        let summaryText = preview?.plainText ?? contentBlocks.first(where: {
            $0.blockType != "image" && $0.blockType != "divider" && !$0.plainText.isEmpty
        })?.plainText ?? cleanTitle

        let completeness = BodyCompletenessPolicy.classifyFeedEntry(
            contentHTML: entryContent.isEmpty ? nil : entryContent,
            contentText: contentPlainText.isEmpty ? nil : contentPlainText,
            summaryText: summaryText.isEmpty ? nil : summaryText
        )

        let resolvedBlocks: [RSSFeedBlock] = completeness == .full ? contentBlocks : []
        let paragraphs: [String] = resolvedBlocks.compactMap { block in
            guard block.blockType != "image" && block.blockType != "divider" else { return nil }
            let trimmed = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let rawDateString = entryPublishedString.isEmpty ? entryUpdatedString : entryPublishedString
        let resolvedCoverURL: String? = {
            if !entryBestMediaURL.isEmpty {
                return entryBestMediaURL
            }
            return contentBlocks.first(where: { $0.blockType == "image" && ($0.mediaRef?.isEmpty == false) })?.mediaRef
        }()
        let entry = RSSFeedEntry(
            title: cleanTitle,
            link: cleanLink,
            summary: summaryText, summaryRichSpans: entrySummaryIsHTML ? preview?.richSpans : nil,
            paragraphs: paragraphs,
            blocks: resolvedBlocks,
            author: entryAuthor.isEmpty ? nil : entryAuthor,
            publishedAt: Self.parseDate(rawDateString),
            coverImageURL: resolvedCoverURL,
            bodyCompleteness: completeness,
            contentVersion: 1
        )
        entries.append(entry)
    }

    private static func normalizedCoverURL(_ raw: String) -> String {
        guard var comps = URLComponents(string: raw) else { return raw }
        if comps.scheme?.lowercased() == "http" {
            comps.scheme = "https"
        }
        if comps.host?.lowercased() == "i.guim.co.uk", comps.path.contains("/img/media/") {
            comps.queryItems = [
                URLQueryItem(name: "width", value: "1200"),
                URLQueryItem(name: "dpr", value: "1"),
                URLQueryItem(name: "s", value: "none"),
                URLQueryItem(name: "crop", value: "none")
            ]
        }
        return comps.url?.absoluteString ?? raw
    }

    private func localName(_ elementName: String) -> String {
        if let colonIndex = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colonIndex)...]).lowercased()
        }
        return elementName.lowercased()
    }

    private func resolveURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.scheme != nil {
            return url.absoluteString
        }
        if let baseURL, let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
            return resolved.absoluteString
        }
        return trimmed
    }

    private static func cleanAuthor(_ raw: String) -> String {
        // Strip email wrapper like "user@example.com (Jane Doe)" -> "Jane Doe"
        if let open = raw.firstIndex(of: "("), let close = raw.lastIndex(of: ")"), open < close {
            let inner = String(raw[raw.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return RSSHTMLContentParser.decodeHTMLEntities(inner) }
        }
        return RSSHTMLContentParser.decodeHTMLEntities(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle().parse(trimmed) {
            return date
        }

        let posixLocale = Locale(identifier: "en_US_POSIX")
        let utc = TimeZone(secondsFromGMT: 0) ?? .gmt
        let strategies: [Date.ParseStrategy] = [
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated), \(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .iso8601(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated), \(day: .defaultDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .iso8601(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated), \(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .specificName(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated), \(day: .defaultDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .specificName(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .iso8601(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .iso8601(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)",
                locale: posixLocale,
                timeZone: utc
            )
        ]
        for strategy in strategies {
            if let date = try? strategy.parse(trimmed) {
                return date
            }
        }
        return nil
    }
}

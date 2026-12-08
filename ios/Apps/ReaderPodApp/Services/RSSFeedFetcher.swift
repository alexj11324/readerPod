import Foundation

// MARK: - RSS / Atom Feed Models

public struct RSSFeedEntry: Sendable, Hashable {
    public let title: String
    public let link: String
    public let summary: String
    public let paragraphs: [String]
    public let author: String?
    public let publishedAt: Date?

    public init(
        title: String,
        link: String,
        summary: String,
        paragraphs: [String],
        author: String?,
        publishedAt: Date?
    ) {
        self.title = title
        self.link = link
        self.summary = summary
        self.paragraphs = paragraphs
        self.author = author
        self.publishedAt = publishedAt
    }
}

public struct ParsedRSSFeed: Sendable {
    public let feedTitle: String?
    public let siteURL: String?
    public let entries: [RSSFeedEntry]

    public init(feedTitle: String?, siteURL: String?, entries: [RSSFeedEntry]) {
        self.feedTitle = feedTitle
        self.siteURL = siteURL
        self.entries = entries
    }
}

public enum RSSFeedFetcherError: Error, LocalizedError, Sendable {
    case invalidURL
    case httpError(Int)
    case parseFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid RSS or Atom feed URL."
        case .httpError(let status):
            return "Feed returned HTTP \(status)."
        case .parseFailed(let detail):
            return "Could not parse feed XML: \(detail)"
        }
    }
}

// MARK: - Live Native RSS 2.0 & Atom XML Fetcher

public final class RSSFeedFetcher: Sendable {
    public static let shared = RSSFeedFetcher()

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchFeed(from urlString: String, maxEntries: Int = 15) async throws -> ParsedRSSFeed {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw RSSFeedFetcherError.invalidURL
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("ReaderPod/1.0 (+https://getreaderpod.app)", forHTTPHeaderField: "User-Agent")
        request.setValue(
            "application/atom+xml, application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.8",
            forHTTPHeaderField: "Accept"
        )

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw RSSFeedFetcherError.httpError(http.statusCode)
        }

        return try parse(data: data, baseURL: url, maxEntries: maxEntries)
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

    private var format: FeedFormat = .unknown
    private var elementStack: [String] = []
    private var currentText: String = ""

    private var inEntry: Bool = false
    private var inAuthor: Bool = false

    private var entryTitle: String = ""
    private var entryLink: String = ""
    private var entrySummary: String = ""
    private var entryContent: String = ""
    private var entryAuthor: String = ""
    private var entryPublishedString: String = ""
    private var entryUpdatedString: String = ""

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
            entryContent = ""
            entryAuthor = ""
            entryPublishedString = ""
            entryUpdatedString = ""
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
                    entryTitle = Self.decodeHTMLEntities(trimmed)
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
                    feedTitle = Self.decodeHTMLEntities(trimmed)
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

        let rawBody = entryContent.count >= entrySummary.count ? entryContent : entrySummary
        let paragraphs = Self.extractParagraphs(fromHTML: rawBody)
        let summaryText: String = {
            let fromSummary = Self.extractParagraphs(fromHTML: entrySummary).first
            if let fromSummary, !fromSummary.isEmpty {
                return fromSummary
            }
            return paragraphs.first ?? cleanTitle
        }()

        let rawDateString = entryPublishedString.isEmpty ? entryUpdatedString : entryPublishedString
        let entry = RSSFeedEntry(
            title: cleanTitle,
            link: cleanLink,
            summary: summaryText,
            paragraphs: paragraphs.isEmpty ? [summaryText] : paragraphs,
            author: entryAuthor.isEmpty ? nil : entryAuthor,
            publishedAt: Self.parseDate(rawDateString)
        )
        entries.append(entry)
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
            if !inner.isEmpty { return decodeHTMLEntities(inner) }
        }
        return decodeHTMLEntities(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func extractParagraphs(fromHTML html: String) -> [String] {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        // Remove <script> and <style> blocks
        var working = html.replacing(#/<(script|style)[^>]*>.*?</\1>/#.ignoresCase().dotMatchesNewlines(), with: "")
        // Turn block separators into double newlines
        working = working.replacing(#/</?(p|div|br|li|blockquote|h[1-6]|tr)[^>]*>/#.ignoresCase(), with: "\n\n")
        // Strip remaining HTML tags
        working = working.replacing(/<[^>]+>/, with: " ")
        working = decodeHTMLEntities(working)

        let rawChunks = working.components(separatedBy: "\n\n")
        var result: [String] = []
        for chunk in rawChunks {
            let collapsed = chunk
                .replacing(/\s+/, with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if collapsed.count >= 20 {
                result.append(collapsed)
            }
            if result.count >= 24 { break }
        }
        return result
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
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

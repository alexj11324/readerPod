import Compression
import CryptoKit
import Foundation
import PDFKit
import ReaderPodCore
import UniformTypeIdentifiers

// MARK: - Imported File Models

public struct ImportedHighlight: Equatable, Hashable, Sendable {
    public let quotedText: String
    public let noteBody: String
    public let location: String?
    public let createdAt: Date?
    public let blockLocatorID: String?

    public init(
        quotedText: String,
        noteBody: String = "",
        location: String? = nil,
        createdAt: Date? = nil,
        blockLocatorID: String? = nil
    ) {
        self.quotedText = quotedText
        self.noteBody = noteBody
        self.location = location
        self.createdAt = createdAt
        self.blockLocatorID = blockLocatorID
    }
}

public struct ImportedLibraryEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let author: String?
    public let domain: String
    public let sourceURL: String
    public let tags: [String]
    public let note: String
    public let blocks: [ContentBlock]
    public let highlights: [ImportedHighlight]
    public let publishedAt: Date?
    public let isFeedSubscription: Bool

    public init(
        id: String = UUID().uuidString,
        title: String,
        author: String? = nil,
        domain: String,
        sourceURL: String,
        tags: [String] = [],
        note: String = "",
        blocks: [ContentBlock] = [],
        highlights: [ImportedHighlight] = [],
        publishedAt: Date? = nil,
        isFeedSubscription: Bool = false
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.domain = domain
        self.sourceURL = sourceURL
        self.tags = tags
        self.note = note
        self.blocks = blocks
        self.highlights = highlights
        self.publishedAt = publishedAt
        self.isFeedSubscription = isFeedSubscription
    }
}

public enum FileImportError: LocalizedError, Sendable {
    case unreadableFile(String)
    case emptyFile(String)
    case unsupportedFileType(String)
    case invalidPDF(String)
    case lockedPDF(String)
    case invalidEPUB(String)
    case drmProtectedEPUB(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let name):
            return "Could not read \"\(name)\". Make sure the file is stored locally and accessible."
        case .emptyFile(let name):
            return "No importable articles, bookmarks, or highlights were found in \"\(name)\"."
        case .unsupportedFileType(let ext):
            return "Unsupported file format (\(ext)). Choose a Kindle My Clippings.txt, CSV, HTML, OPML, JSON, PDF, EPUB, TXT, or Markdown file."
        case .invalidPDF(let name):
            return "Could not open \"\(name)\" as a PDF document."
        case .lockedPDF(let name):
            return "\"\(name)\" is password-protected and cannot be imported until unlocked."
        case .invalidEPUB(let name):
            return "\"\(name)\" is not a valid EPUB archive."
        case .drmProtectedEPUB:
            return "This EPUB is DRM-protected and cannot be imported. Use a DRM-free EPUB instead."
        }
    }
}

public struct FileImportSummary: Equatable, Sendable {
    public let itemsAdded: Int
    public let highlightsAdded: Int
    public let feedsAdded: Int

    public init(itemsAdded: Int, highlightsAdded: Int, feedsAdded: Int = 0) {
        self.itemsAdded = itemsAdded
        self.highlightsAdded = highlightsAdded
        self.feedsAdded = feedsAdded
    }

    public var totalAdded: Int {
        itemsAdded + highlightsAdded + feedsAdded
    }
}

// MARK: - Kindle Clippings Parser (`My Clippings.txt`)

public enum KindleClippingsParser {
    private enum ClippingKind {
        case highlight
        case note
        case bookmark
    }

    private struct RawClipping {
        let title: String
        let author: String?
        let kind: ClippingKind
        let location: String?
        let addedDate: Date?
        let body: String
    }

    /// Returns true if the text matches Amazon Kindle's `My Clippings.txt` format.
    public static func isKindleClippings(_ text: String) -> Bool {
        let normalized = normalizeNewlines(stripBOM(text))
        guard normalized.contains("==========") else { return false }
        let lower = normalized.lowercased()
        return lower.contains("- your highlight")
            || lower.contains("- your note")
            || lower.contains("- your bookmark")
            || lower.contains("| location ")
            || lower.contains("| added on ")
            || normalized.contains("| 位置")
            || normalized.contains("您在第")
    }

    /// Parses Amazon Kindle `My Clippings.txt` into one `ImportedLibraryEntry` per book.
    public static func parse(_ text: String) -> [ImportedLibraryEntry] {
        let normalized = normalizeNewlines(stripBOM(text))
        let rawRecords = normalized.components(separatedBy: "==========")

        var orderedKeys: [String] = []
        var grouped: [String: (title: String, author: String?, clippings: [RawClipping])] = [:]

        for rawRecord in rawRecords {
            let trimmedRecord = rawRecord.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRecord.isEmpty else { continue }

            let lines = trimmedRecord.components(separatedBy: "\n")
            guard lines.count >= 2 else { continue }

            let headerLine = stripBOM(lines[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let metaLine = lines[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !headerLine.isEmpty, metaLine.hasPrefix("-") else { continue }

            let (title, author) = parseTitleAndAuthor(from: headerLine)
            guard !title.isEmpty else { continue }

            let (kind, location, addedDate) = parseMetadataLine(metaLine)
            let bodyLines = lines.dropFirst(2)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let body = bodyLines.joined(separator: "\n")

            if kind == .bookmark && body.isEmpty {
                continue
            }
            guard !body.isEmpty else { continue }

            let clipping = RawClipping(
                title: title,
                author: author,
                kind: kind,
                location: location,
                addedDate: addedDate,
                body: body
            )

            let groupKey = "\(title.lowercased())|||\(author?.lowercased() ?? "")"
            if grouped[groupKey] == nil {
                orderedKeys.append(groupKey)
                grouped[groupKey] = (title: title, author: author, clippings: [clipping])
            } else {
                grouped[groupKey]?.clippings.append(clipping)
            }
        }

        var entries: [ImportedLibraryEntry] = []
        for key in orderedKeys {
            guard let group = grouped[key] else { continue }

            // Merge consecutive notes onto the preceding highlight when applicable, and deduplicate exact highlights.
            var mergedItems: [(quote: String, note: String, location: String?, date: Date?)] = []
            var seenQuotes = Set<String>()

            for clipping in group.clippings {
                switch clipping.kind {
                case .highlight, .bookmark:
                    let normalizedQuote = clipping.body.lowercased()
                    if seenQuotes.contains(normalizedQuote) {
                        continue
                    }
                    seenQuotes.insert(normalizedQuote)
                    mergedItems.append((
                        quote: clipping.body,
                        note: "",
                        location: clipping.location,
                        date: clipping.addedDate
                    ))
                case .note:
                    if !mergedItems.isEmpty && mergedItems[mergedItems.count - 1].note.isEmpty {
                        mergedItems[mergedItems.count - 1].note = clipping.body
                    } else {
                        mergedItems.append((
                            quote: clipping.body,
                            note: "Kindle Note",
                            location: clipping.location,
                            date: clipping.addedDate
                        ))
                    }
                }
            }

            guard !mergedItems.isEmpty else { continue }

            var blocks: [ContentBlock] = []
            var highlights: [ImportedHighlight] = []

            let introText: String = {
                if let author = group.author, !author.isEmpty {
                    return "Imported \(mergedItems.count) Kindle clipping\(mergedItems.count == 1 ? "" : "s") from \(group.title) by \(author)."
                }
                return "Imported \(mergedItems.count) Kindle clipping\(mergedItems.count == 1 ? "" : "s") from \(group.title)."
            }()
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: introText),
                    position: 0,
                    blockType: "paragraph",
                    plainText: introText
                )
            )

            var position = 1
            for item in mergedItems {
                if let location = item.location, !location.isEmpty {
                    let headingText = location
                    blocks.append(
                        ContentBlock(
                            locatorID: LocatorBuilder.blockLocator(position: position, plainText: headingText),
                            position: position,
                            blockType: "heading",
                            level: 3,
                            plainText: headingText
                        )
                    )
                    position += 1
                }

                let quoteLocator = LocatorBuilder.blockLocator(position: position, plainText: item.quote)
                blocks.append(
                    ContentBlock(
                        locatorID: quoteLocator,
                        position: position,
                        blockType: "quote",
                        plainText: item.quote
                    )
                )
                position += 1

                if !item.note.isEmpty && item.note != "Kindle Note" {
                    let noteText = "Note: \(item.note)"
                    blocks.append(
                        ContentBlock(
                            locatorID: LocatorBuilder.blockLocator(position: position, plainText: noteText),
                            position: position,
                            blockType: "paragraph",
                            plainText: noteText
                        )
                    )
                    position += 1
                }

                highlights.append(
                    ImportedHighlight(
                        quotedText: item.quote,
                        noteBody: item.note,
                        location: item.location,
                        createdAt: item.date,
                        blockLocatorID: quoteLocator
                    )
                )
            }

            let slug = makeSlug(from: group.title)
            let latestDate = mergedItems.compactMap(\.date).max()
            entries.append(
                ImportedLibraryEntry(
                    title: group.title,
                    author: group.author,
                    domain: "kindle.amazon.com",
                    sourceURL: "https://kindle.amazon.com/clippings/\(slug)",
                    tags: ["kindle", "highlights"],
                    note: introText,
                    blocks: blocks,
                    highlights: highlights,
                    publishedAt: latestDate
                )
            )
        }

        return entries
    }

    private static func parseTitleAndAuthor(from line: String) -> (title: String, author: String?) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")"), let openIdx = findMatchingOpenParen(in: trimmed) else {
            return (trimmed, nil)
        }
        let titlePart = String(trimmed[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let afterOpen = trimmed.index(after: openIdx)
        let beforeClose = trimmed.index(before: trimmed.endIndex)
        guard afterOpen < beforeClose, !titlePart.isEmpty else {
            return (trimmed, nil)
        }
        let authorPart = String(trimmed[afterOpen..<beforeClose]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (titlePart, authorPart.isEmpty ? nil : authorPart)
    }

    private static func findMatchingOpenParen(in text: String) -> String.Index? {
        var depth = 0
        var idx = text.endIndex
        while idx > text.startIndex {
            idx = text.index(before: idx)
            let ch = text[idx]
            if ch == ")" {
                depth += 1
            } else if ch == "(" {
                depth -= 1
                if depth == 0 {
                    return idx
                }
            }
        }
        return nil
    }

    private static func parseMetadataLine(_ line: String) -> (ClippingKind, String?, Date?) {
        let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: "- ").union(.whitespaces))
        let lower = cleaned.lowercased()

        let kind: ClippingKind
        if lower.contains("note") || cleaned.contains("笔记") {
            kind = .note
        } else if lower.contains("bookmark") || cleaned.contains("书签") {
            kind = .bookmark
        } else {
            kind = .highlight
        }

        let segments = cleaned
            .components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        var locationParts: [String] = []
        var addedDate: Date? = nil

        for segment in segments {
            let segLower = segment.lowercased()
            if segLower.hasPrefix("added on ") {
                let dateText = String(segment.dropFirst("Added on ".count)).trimmingCharacters(in: .whitespaces)
                addedDate = parseKindleDate(dateText)
            } else if segment.hasPrefix("添加于 ") {
                let dateText = String(segment.dropFirst("添加于 ".count)).trimmingCharacters(in: .whitespaces)
                addedDate = parseKindleDate(dateText)
            } else if segLower.contains("location") || segment.contains("位置") {
                locationParts.append(segment)
            } else if segLower.contains("page ") || segment.contains("页") {
                if let range = segment.range(of: "on page ", options: .caseInsensitive) {
                    locationParts.append("Page \(segment[range.upperBound...].trimmingCharacters(in: .whitespaces))")
                } else if let range = segment.range(of: "page ", options: .caseInsensitive) {
                    locationParts.append("Page \(segment[range.upperBound...].trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        let location = locationParts.isEmpty ? nil : locationParts.joined(separator: " · ")
        return (kind, location, addedDate)
    }

    private static func parseKindleDate(_ raw: String) -> Date? {
        let posixLocale = Locale(identifier: "en_US_POSIX")
        let zhLocale = Locale(identifier: "zh_CN")
        let strategies: [Date.ParseStrategy] = [
            Date.ParseStrategy(
                format: "\(weekday: .wide), \(month: .wide) \(day: .defaultDigits), \(year: .defaultDigits) \(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits):\(second: .twoDigits) \(dayPeriod: .standard(.abbreviated))",
                locale: posixLocale,
                timeZone: .current
            ),
            Date.ParseStrategy(
                format: "\(weekday: .wide), \(day: .defaultDigits) \(month: .wide) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: posixLocale,
                timeZone: .current
            ),
            Date.ParseStrategy(
                format: "\(weekday: .wide), \(month: .wide) \(day: .defaultDigits), \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: posixLocale,
                timeZone: .current
            ),
            Date.ParseStrategy(
                format: "\(month: .wide) \(day: .defaultDigits), \(year: .defaultDigits) \(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits):\(second: .twoDigits) \(dayPeriod: .standard(.abbreviated))",
                locale: posixLocale,
                timeZone: .current
            ),
            Date.ParseStrategy(
                format: "\(year: .defaultDigits)年\(month: .defaultDigits)月\(day: .defaultDigits)日\(weekday: .wide) \(dayPeriod: .standard(.abbreviated)) \(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: zhLocale,
                timeZone: .current
            ),
            Date.ParseStrategy(
                format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: posixLocale,
                timeZone: .current
            )
        ]
        for strategy in strategies {
            if let date = try? strategy.parse(raw) {
                return date
            }
        }
        return nil
    }
}

// MARK: - Bookmark CSV & HTML Parser (Pocket / Instapaper / Raindrop / Generic)

public enum BookmarkCSVParser {
    private struct CSVAggregatedGroup {
        var title: String
        var author: String?
        let domain: String
        let sourceURL: String
        var tags: [String]
        var note: String
        var publishedAt: Date?
        var highlights: [ImportedHighlight]
        var seenQuotes: Set<String>
    }

    /// Parses RFC-4180 CSV exports from Pocket, Instapaper, Raindrop, Readwise, or generic CSVs.
    /// Supports Readwise book exports without URLs (synthesizing stable `readwise://book/<slug>` URLs)
    /// and aggregates multiple highlight rows for the same article or book.
    public static func parseCSV(_ text: String) -> [ImportedLibraryEntry] {
        let normalized = normalizeNewlines(stripBOM(text))
        let rows = parseRFC4180Rows(normalized)
        guard !rows.isEmpty else { return [] }

        let firstRow = rows[0]
        let hasHeader = !firstRow.contains(where: { isHTTPURL($0) })

        var urlCol: Int?
        var titleCol: Int?
        var authorCol: Int?
        var tagsCol: Int?
        var selectionCol: Int?
        var noteCol: Int?
        var locationCol: Int?
        var dateCol: Int?

        let dataStartIndex: Int
        if hasHeader {
            dataStartIndex = 1
            for (index, rawHeader) in firstRow.enumerated() {
                let header = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if urlCol == nil, [
                    "url", "given_url", "resolved_url", "source_url", "source url",
                    "document_url", "document url", "book_url", "book url", "link", "href", "uri", "address"
                ].contains(header) {
                    urlCol = index
                } else if titleCol == nil, [
                    "title", "book title", "book_title", "name", "given_title",
                    "resolved_title", "article_title", "document_title"
                ].contains(header) {
                    titleCol = index
                } else if authorCol == nil, [
                    "author", "book author", "book_author", "authors", "creator", "byline"
                ].contains(header) {
                    authorCol = index
                } else if tagsCol == nil, [
                    "tags", "tag", "document tags", "document_tags", "folder",
                    "folders", "labels", "categories", "collection"
                ].contains(header) {
                    tagsCol = index
                } else if selectionCol == nil, [
                    "selection", "highlight", "quote", "excerpt", "text"
                ].contains(header) {
                    selectionCol = index
                } else if noteCol == nil, [
                    "note", "notes", "description", "summary", "comment"
                ].contains(header) {
                    noteCol = index
                } else if locationCol == nil, ["location", "page", "position"].contains(header) {
                    locationCol = index
                } else if dateCol == nil, [
                    "time_added", "timestamp", "created", "created_at",
                    "saved_at", "date", "highlighted at", "highlighted_at"
                ].contains(header) {
                    dateCol = index
                }
            }
        } else {
            dataStartIndex = 0
            urlCol = firstRow.firstIndex(where: { isHTTPURL($0) })
            if let uCol = urlCol, firstRow.count > 1 {
                titleCol = uCol == 0 ? 1 : 0
            }
        }

        // Fallback: sniff URL column from the first data rows if header name was unusual.
        if urlCol == nil {
            let sampleRows = rows.dropFirst(dataStartIndex).prefix(5)
            outer: for row in sampleRows {
                for (index, cell) in row.enumerated() where isHTTPURL(cell) {
                    urlCol = index
                    break outer
                }
            }
        }

        let canParseReadwiseBooksWithoutURL = titleCol != nil && (selectionCol != nil || noteCol != nil)
        guard urlCol != nil || canParseReadwiseBooksWithoutURL else { return [] }

        var orderedKeys: [String] = []
        var grouped: [String: CSVAggregatedGroup] = [:]

        for row in rows.dropFirst(dataStartIndex) {
            let rawURL = urlCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawTitle = titleCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawAuthor = authorCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawTags = tagsCol.flatMap { $0 < row.count ? row[$0] : nil } ?? ""
            let tags = parseTagList(rawTags)
            let selection = selectionCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let note = noteCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let location = locationCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let publishedAt = dateCol.flatMap { $0 < row.count ? parseFlexibleDate(row[$0]) : nil }

            let resolvedGroupKey: String
            let resolvedSourceURL: String
            let resolvedDomain: String
            let resolvedTitle: String

            if isHTTPURL(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() {
                resolvedGroupKey = "url:\(rawURL.lowercased())"
                resolvedSourceURL = rawURL
                resolvedDomain = host
                resolvedTitle = rawTitle.isEmpty ? fallbackTitle(from: parsedURL) : rawTitle
            } else if !rawTitle.isEmpty && (!selection.isEmpty || !note.isEmpty) {
                let slugSeed = rawAuthor.isEmpty ? rawTitle : "\(rawTitle) \(rawAuthor)"
                let slug = makeSlug(from: slugSeed)
                resolvedGroupKey = "readwise:\(slug)"
                resolvedSourceURL = "readwise://book/\(slug)"
                resolvedDomain = "readwise.io"
                resolvedTitle = rawTitle
            } else {
                continue
            }

            if grouped[resolvedGroupKey] == nil {
                orderedKeys.append(resolvedGroupKey)
                grouped[resolvedGroupKey] = CSVAggregatedGroup(
                    title: resolvedTitle,
                    author: rawAuthor.isEmpty ? nil : rawAuthor,
                    domain: resolvedDomain,
                    sourceURL: resolvedSourceURL,
                    tags: [],
                    note: selection.isEmpty ? note : "",
                    publishedAt: publishedAt,
                    highlights: [],
                    seenQuotes: []
                )
            }

            guard var group = grouped[resolvedGroupKey] else { continue }
            if group.author == nil && !rawAuthor.isEmpty {
                group.author = rawAuthor
            }
            for tag in tags where !group.tags.contains(tag) {
                group.tags.append(tag)
            }
            if let publishedAt {
                if let existingDate = group.publishedAt {
                    if publishedAt > existingDate {
                        group.publishedAt = publishedAt
                    }
                } else {
                    group.publishedAt = publishedAt
                }
            }

            if !selection.isEmpty {
                let normalizedQuote = selection.lowercased()
                if group.seenQuotes.insert(normalizedQuote).inserted {
                    let cleanLoc = (location?.isEmpty == false) ? location : nil
                    group.highlights.append(
                        ImportedHighlight(
                            quotedText: selection,
                            noteBody: note,
                            location: cleanLoc,
                            createdAt: publishedAt
                        )
                    )
                } else if !note.isEmpty,
                          let existingIdx = group.highlights.firstIndex(where: { $0.quotedText.lowercased() == normalizedQuote }),
                          group.highlights[existingIdx].noteBody.isEmpty {
                    let existing = group.highlights[existingIdx]
                    group.highlights[existingIdx] = ImportedHighlight(
                        quotedText: existing.quotedText,
                        noteBody: note,
                        location: existing.location,
                        createdAt: existing.createdAt,
                        blockLocatorID: existing.blockLocatorID
                    )
                }
            } else if !note.isEmpty && group.note.isEmpty {
                group.note = note
            }

            grouped[resolvedGroupKey] = group
        }

        var entries: [ImportedLibraryEntry] = []
        for key in orderedKeys {
            guard let group = grouped[key] else { continue }
            if isHTTPURL(group.sourceURL) {
                entries.append(
                    ImportedLibraryEntry(
                        title: group.title,
                        author: group.author,
                        domain: group.domain,
                        sourceURL: group.sourceURL,
                        tags: group.tags,
                        note: group.note,
                        blocks: [],
                        highlights: group.highlights,
                        publishedAt: group.publishedAt
                    )
                )
            } else {
                let built = buildHighlightBookEntry(
                    title: group.title,
                    author: group.author,
                    domain: group.domain,
                    sourceURL: group.sourceURL,
                    tags: group.tags,
                    note: group.note,
                    highlights: group.highlights,
                    publishedAt: group.publishedAt
                )
                entries.append(built)
            }
        }

        return entries
    }

    /// Synthesizes readable `ContentBlock`s and linked `ImportedHighlight`s for highlight-only books
    /// (such as Readwise CSV/JSON exports without a web URL).
    internal static func buildHighlightBookEntry(
        title: String,
        author: String?,
        domain: String,
        sourceURL: String,
        tags: [String],
        note: String,
        highlights: [ImportedHighlight],
        publishedAt: Date?
    ) -> ImportedLibraryEntry {
        var blocks: [ContentBlock] = []
        var linkedHighlights: [ImportedHighlight] = []

        let count = highlights.count
        let introText: String = {
            if count > 0 {
                if let author, !author.isEmpty {
                    return "Imported \(count) Readwise highlight\(count == 1 ? "" : "s") from \(title) by \(author)."
                }
                return "Imported \(count) Readwise highlight\(count == 1 ? "" : "s") from \(title)."
            }
            return note.isEmpty ? "Imported from Readwise." : note
        }()

        blocks.append(
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 0, plainText: introText),
                position: 0,
                blockType: "paragraph",
                plainText: introText
            )
        )

        var position = 1
        for highlight in highlights {
            if let loc = highlight.location, !loc.isEmpty {
                let heading = loc.lowercased().hasPrefix("location") || loc.lowercased().hasPrefix("page")
                    ? loc
                    : "Location \(loc)"
                blocks.append(
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: position, plainText: heading),
                        position: position,
                        blockType: "heading",
                        level: 3,
                        plainText: heading
                    )
                )
                position += 1
            }

            let quoteLocator = LocatorBuilder.blockLocator(position: position, plainText: highlight.quotedText)
            blocks.append(
                ContentBlock(
                    locatorID: quoteLocator,
                    position: position,
                    blockType: "quote",
                    plainText: highlight.quotedText
                )
            )
            position += 1

            if !highlight.noteBody.isEmpty {
                let noteText = "Note: \(highlight.noteBody)"
                blocks.append(
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: position, plainText: noteText),
                        position: position,
                        blockType: "paragraph",
                        plainText: noteText
                    )
                )
                position += 1
            }

            linkedHighlights.append(
                ImportedHighlight(
                    quotedText: highlight.quotedText,
                    noteBody: highlight.noteBody,
                    location: highlight.location,
                    createdAt: highlight.createdAt,
                    blockLocatorID: quoteLocator
                )
            )
        }

        var mergedTags = tags
        for required in ["readwise", "highlights"] where !mergedTags.contains(required) {
            mergedTags.append(required)
        }

        return ImportedLibraryEntry(
            title: title,
            author: author,
            domain: domain,
            sourceURL: sourceURL,
            tags: mergedTags,
            note: note.isEmpty ? introText : note,
            blocks: blocks,
            highlights: linkedHighlights,
            publishedAt: publishedAt
        )
    }

    /// Returns true if an HTML document appears to be a Netscape/Pocket/Instapaper/browser bookmark export.
    public static func isHTMLBookmarks(_ html: String) -> Bool {
        let lower = html.lowercased()
        if lower.contains("netscape-bookmark-file") || lower.contains("<dt><a ") || lower.contains("ril_export") {
            return true
        }
        let anchorRegex = #/<a\s+[^>]*href\s*=\s*["']https?:///#.ignoresCase()
        let linkCount = html.matches(of: anchorRegex).count
        let paragraphCount = lower.components(separatedBy: "<p").count - 1
        return linkCount >= 3 && paragraphCount <= 2
    }

    /// Parses HTML bookmark exports (`<a href="...">Title</a>`, including Pocket/Instapaper/browser exports).
    public static func parseHTMLBookmarks(_ html: String) -> [ImportedLibraryEntry] {
        let anchorRegex = #/<a\s+([^>]+)>([\s\S]*?)</a>/#.ignoresCase()
        let matches = html.matches(of: anchorRegex)

        var seenURLs = Set<String>()
        var entries: [ImportedLibraryEntry] = []

        for match in matches {
            let attributesText = String(match.output.1)
            let rawInnerTitle = String(match.output.2)

            guard let rawHref = extractHTMLAttribute("href", from: attributesText) else { continue }
            let cleanURL = decodeHTMLEntities(rawHref).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isHTTPURL(cleanURL), let parsedURL = URL(string: cleanURL), let host = parsedURL.host?.lowercased() else {
                continue
            }

            let dedupKey = cleanURL.lowercased()
            guard !seenURLs.contains(dedupKey) else { continue }
            seenURLs.insert(dedupKey)

            let strippedTitle = decodeHTMLEntities(stripHTMLTags(rawInnerTitle))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = strippedTitle.isEmpty ? fallbackTitle(from: parsedURL) : strippedTitle

            let rawTags = extractHTMLAttribute("tags", from: attributesText) ?? ""
            let tags = parseTagList(decodeHTMLEntities(rawTags))

            let addDate = extractHTMLAttribute("add_date", from: attributesText).flatMap { parseFlexibleDate($0) }

            entries.append(
                ImportedLibraryEntry(
                    title: title,
                    author: nil,
                    domain: host,
                    sourceURL: cleanURL,
                    tags: tags,
                    note: "",
                    blocks: [],
                    highlights: [],
                    publishedAt: addDate
                )
            )
        }

        return entries
    }

    /// RFC-4180 compliant CSV parser supporting quoted fields, escaped `""`, and multiline quoted cells.
    public static func parseRFC4180Rows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false

        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        currentField.append("\"")
                        i += 2
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    currentField.append(ch)
                }
            } else {
                if ch == "\"" && currentField.isEmpty {
                    inQuotes = true
                } else if ch == "," {
                    currentRow.append(currentField)
                    currentField = ""
                } else if ch == "\n" {
                    currentRow.append(currentField)
                    if currentRow.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                        rows.append(currentRow)
                    }
                    currentRow = []
                    currentField = ""
                } else {
                    currentField.append(ch)
                }
            }
            i += 1
        }

        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            if currentRow.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                rows.append(currentRow)
            }
        }

        return rows
    }

    private static func extractHTMLAttribute(_ name: String, from attributes: String) -> String? {
        let pattern = #"(?:^|\s)\#(name)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? Regex(pattern).ignoresCase(),
              let match = attributes.firstMatch(of: regex) else {
            return nil
        }
        for group in 1...3 where group < match.output.count {
            if let value = match.output[group].substring {
                return String(value)
            }
        }
        return nil
    }

    private static func parseTagList(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",;|")
        return raw
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    internal static func parseFlexibleDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed), seconds > 100_000 {
            let normalizedSeconds = seconds > 10_000_000_000 ? seconds / 1000.0 : seconds
            return Date(timeIntervalSince1970: normalizedSeconds)
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle().parse(trimmed) {
            return date
        }
        // Handle Readwise / SQL timestamps such as "2024-03-15 14:22:10+00:00" or "2024-03-15 14:22:10".
        if trimmed.count >= 19, trimmed.contains(" "), !trimmed.contains("T") {
            let isoCandidate = trimmed.replacingOccurrences(of: " ", with: "T", options: [], range: trimmed.range(of: " "))
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(isoCandidate) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle().parse(isoCandidate) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle().parse("\(isoCandidate)Z") {
                return date
            }
        }
        return nil
    }

    internal static func fallbackTitle(from url: URL) -> String {
        let pathComponent = url.lastPathComponent
        if pathComponent.isEmpty || pathComponent == "/" {
            return url.host ?? url.absoluteString
        }
        return pathComponent
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }
}

// MARK: - OPML Subscription & Outline Parser

public enum OPMLParser {
    public static func isOPML(_ xml: String) -> Bool {
        let lower = xml.lowercased()
        return lower.contains("<opml") || (lower.contains("<outline") && lower.contains("xmlurl"))
    }

    public static func parse(_ xml: String) -> [ImportedLibraryEntry] {
        let cleaned = stripBOM(xml).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let data = cleaned.data(using: .utf8) else { return [] }

        let delegate = OPMLXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        let ok = parser.parse()

        if ok && !delegate.entries.isEmpty {
            return delegate.entries
        }
        // Fallback for slightly malformed OPML files (e.g. unescaped '&' in titles or URLs):
        // when XMLParser stops early (!ok), merge unique entries from regex fallback so later feeds aren't dropped.
        let fallbackEntries = parseWithRegexFallback(cleaned)
        if delegate.entries.isEmpty {
            return fallbackEntries
        }
        var merged = delegate.entries
        var seenKeys = Set(
            delegate.entries.map { entry in
                (entry.isFeedSubscription ? "feed:" : "link:") + entry.sourceURL.lowercased()
            }
        )
        for entry in fallbackEntries {
            let key = (entry.isFeedSubscription ? "feed:" : "link:") + entry.sourceURL.lowercased()
            if seenKeys.insert(key).inserted {
                merged.append(entry)
            }
        }
        return merged
    }

    private final class OPMLXMLDelegate: NSObject, XMLParserDelegate {
        var entries: [ImportedLibraryEntry] = []
        private var seenURLs = Set<String>()
        private var folderStack: [String] = []
        private var pushedFolderStack: [Bool] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard elementName.lowercased() == "outline" else { return }
            let attrs = Dictionary(
                attributeDict.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) },
                uniquingKeysWith: { first, _ in first }
            )

            let xmlURL = attrs["xmlurl"] ?? ""
            let htmlURL = attrs["htmlurl"] ?? attrs["url"] ?? ""
            let rawTitle = (attrs["title"]?.isEmpty == false ? attrs["title"] : nil)
                ?? (attrs["text"]?.isEmpty == false ? attrs["text"] : nil)
                ?? ""
            let description = attrs["description"] ?? ""

            if isHTTPURL(xmlURL), let parsedURL = URL(string: xmlURL), let host = parsedURL.host?.lowercased() {
                pushedFolderStack.append(false)
                let dedupKey = "feed:\(xmlURL.lowercased())"
                guard seenURLs.insert(dedupKey).inserted else { return }

                var tags = ["opml", "feed"]
                for folder in folderStack {
                    let normalizedTag = folder.lowercased()
                    if !normalizedTag.isEmpty && !tags.contains(normalizedTag) {
                        tags.append(normalizedTag)
                    }
                }
                let title = rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle
                entries.append(
                    ImportedLibraryEntry(
                        title: title,
                        author: nil,
                        domain: host,
                        sourceURL: xmlURL,
                        tags: tags,
                        note: description.isEmpty ? htmlURL : description,
                        blocks: [],
                        highlights: [],
                        publishedAt: nil,
                        isFeedSubscription: true
                    )
                )
            } else if isHTTPURL(htmlURL), let parsedURL = URL(string: htmlURL), let host = parsedURL.host?.lowercased() {
                pushedFolderStack.append(false)
                let dedupKey = "link:\(htmlURL.lowercased())"
                guard seenURLs.insert(dedupKey).inserted else { return }

                var tags = ["opml"]
                for folder in folderStack {
                    let normalizedTag = folder.lowercased()
                    if !normalizedTag.isEmpty && !tags.contains(normalizedTag) {
                        tags.append(normalizedTag)
                    }
                }
                let title = rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle
                entries.append(
                    ImportedLibraryEntry(
                        title: title,
                        author: nil,
                        domain: host,
                        sourceURL: htmlURL,
                        tags: tags,
                        note: description,
                        blocks: [],
                        highlights: [],
                        publishedAt: nil,
                        isFeedSubscription: false
                    )
                )
            } else if !rawTitle.isEmpty {
                folderStack.append(rawTitle)
                pushedFolderStack.append(true)
            } else {
                pushedFolderStack.append(false)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard elementName.lowercased() == "outline" else { return }
            if let didPush = pushedFolderStack.popLast(), didPush, !folderStack.isEmpty {
                folderStack.removeLast()
            }
        }
    }

    private static func parseWithRegexFallback(_ xml: String) -> [ImportedLibraryEntry] {
        let outlineRegex = #/<outline\s+([^>]+)/?>/#.ignoresCase()
        let matches = xml.matches(of: outlineRegex)
        var seenURLs = Set<String>()
        var entries: [ImportedLibraryEntry] = []

        for match in matches {
            let attrText = String(match.output.1)
            let xmlURL = extractXMLAttribute("xmlUrl", from: attrText).map(decodeHTMLEntities)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let htmlURL = (extractXMLAttribute("htmlUrl", from: attrText) ?? extractXMLAttribute("url", from: attrText))
                .map(decodeHTMLEntities)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawTitle = (extractXMLAttribute("title", from: attrText) ?? extractXMLAttribute("text", from: attrText))
                .map(decodeHTMLEntities)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if isHTTPURL(xmlURL), let parsedURL = URL(string: xmlURL), let host = parsedURL.host?.lowercased() {
                guard seenURLs.insert("feed:\(xmlURL.lowercased())").inserted else { continue }
                entries.append(
                    ImportedLibraryEntry(
                        title: rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle,
                        author: nil,
                        domain: host,
                        sourceURL: xmlURL,
                        tags: ["opml", "feed"],
                        note: htmlURL,
                        blocks: [],
                        highlights: [],
                        publishedAt: nil,
                        isFeedSubscription: true
                    )
                )
            } else if isHTTPURL(htmlURL), let parsedURL = URL(string: htmlURL), let host = parsedURL.host?.lowercased() {
                guard seenURLs.insert("link:\(htmlURL.lowercased())").inserted else { continue }
                entries.append(
                    ImportedLibraryEntry(
                        title: rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle,
                        author: nil,
                        domain: host,
                        sourceURL: htmlURL,
                        tags: ["opml"],
                        note: "",
                        blocks: [],
                        highlights: [],
                        publishedAt: nil,
                        isFeedSubscription: false
                    )
                )
            }
        }
        return entries
    }

    private static func extractXMLAttribute(_ name: String, from attributes: String) -> String? {
        let pattern = #"(?:^|\s)\#(name)\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? Regex(pattern).ignoresCase(),
              let match = attributes.firstMatch(of: regex) else {
            return nil
        }
        for idx in 1...2 where idx < match.output.count {
            if let value = match.output[idx].substring {
                return String(value)
            }
        }
        return nil
    }
}

// MARK: - JSON Bookmark & Highlight Export Parser (Matter / Pocket / Instapaper / Omnivore / Readwise)

public enum JSONBookmarkParser {
    private struct AggregatedJSONGroup {
        var title: String
        var author: String?
        let domain: String
        let sourceURL: String
        var tags: [String]
        var note: String
        var publishedAt: Date?
        var highlights: [ImportedHighlight]
        var seenQuotes: Set<String>
    }

    public static func parse(_ text: String) -> [ImportedLibraryEntry] {
        guard let data = stripBOM(text).data(using: .utf8) else { return [] }
        return parse(data)
    }

    public static func parse(_ data: Data) -> [ImportedLibraryEntry] {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return []
        }

        let rawObjects = extractObjectArray(from: json)
        guard !rawObjects.isEmpty else { return [] }

        var orderedKeys: [String] = []
        var grouped: [String: AggregatedJSONGroup] = [:]

        for obj in rawObjects {
            let lowered = Dictionary(
                obj.map { ($0.key.lowercased(), $0.value) },
                uniquingKeysWith: { first, _ in first }
            )

            let rawURL = firstString(in: lowered, keys: [
                "url", "source_url", "sourceurl", "original_url", "originalurl",
                "canonical_url", "canonicalurl", "resolved_url", "given_url", "link", "href"
            ]) ?? ""
            let rawTitle = firstString(in: lowered, keys: [
                "title", "resolved_title", "given_title", "book_title", "booktitle", "name"
            ]) ?? ""
            let rawAuthor = extractAuthor(from: lowered)
            let tags = extractTags(from: lowered)
            let note = firstString(in: lowered, keys: [
                "note", "notes", "description", "excerpt", "summary"
            ]) ?? ""
            let publishedAt = extractDate(from: lowered)
            let extractedHighlights = extractHighlights(from: lowered, defaultNote: note, defaultDate: publishedAt)

            let groupKey: String
            let sourceURL: String
            let domain: String
            let title: String

            if isHTTPURL(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() {
                groupKey = "url:\(rawURL.lowercased())"
                sourceURL = rawURL
                domain = host
                title = rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle
            } else if !rawTitle.isEmpty && (!extractedHighlights.isEmpty || !note.isEmpty) {
                let slugSeed = (rawAuthor?.isEmpty == false) ? "\(rawTitle) \(rawAuthor ?? "")" : rawTitle
                let slug = makeSlug(from: slugSeed)
                groupKey = "readwise:\(slug)"
                sourceURL = "readwise://book/\(slug)"
                domain = "readwise.io"
                title = rawTitle
            } else {
                continue
            }

            if grouped[groupKey] == nil {
                orderedKeys.append(groupKey)
                grouped[groupKey] = AggregatedJSONGroup(
                    title: title,
                    author: rawAuthor,
                    domain: domain,
                    sourceURL: sourceURL,
                    tags: [],
                    note: extractedHighlights.isEmpty ? note : "",
                    publishedAt: publishedAt,
                    highlights: [],
                    seenQuotes: []
                )
            }

            guard var group = grouped[groupKey] else { continue }
            if group.author == nil, let rawAuthor, !rawAuthor.isEmpty {
                group.author = rawAuthor
            }
            for tag in tags where !group.tags.contains(tag) {
                group.tags.append(tag)
            }
            if let publishedAt {
                if let existingDate = group.publishedAt {
                    if publishedAt > existingDate {
                        group.publishedAt = publishedAt
                    }
                } else {
                    group.publishedAt = publishedAt
                }
            }
            for highlight in extractedHighlights {
                let norm = highlight.quotedText.lowercased()
                if group.seenQuotes.insert(norm).inserted {
                    group.highlights.append(highlight)
                }
            }
            if group.note.isEmpty && !note.isEmpty && extractedHighlights.isEmpty {
                group.note = note
            }
            grouped[groupKey] = group
        }

        var entries: [ImportedLibraryEntry] = []
        for key in orderedKeys {
            guard let group = grouped[key] else { continue }
            if isHTTPURL(group.sourceURL) {
                entries.append(
                    ImportedLibraryEntry(
                        title: group.title,
                        author: group.author,
                        domain: group.domain,
                        sourceURL: group.sourceURL,
                        tags: group.tags,
                        note: group.note,
                        blocks: [],
                        highlights: group.highlights,
                        publishedAt: group.publishedAt
                    )
                )
            } else {
                entries.append(
                    BookmarkCSVParser.buildHighlightBookEntry(
                        title: group.title,
                        author: group.author,
                        domain: group.domain,
                        sourceURL: group.sourceURL,
                        tags: group.tags,
                        note: group.note,
                        highlights: group.highlights,
                        publishedAt: group.publishedAt
                    )
                )
            }
        }
        return entries
    }

    private static func extractObjectArray(from json: Any) -> [[String: Any]] {
        if let arr = json as? [[String: Any]] {
            return arr
        }
        if let dict = json as? [String: Any] {
            let loweredKeys = Set(dict.keys.map { $0.lowercased() })
            let hasEntryIdentity = loweredKeys.contains("title")
                || loweredKeys.contains("resolved_title")
                || loweredKeys.contains("given_title")
                || loweredKeys.contains("book_title")
                || loweredKeys.contains("booktitle")
                || loweredKeys.contains("url")
                || loweredKeys.contains("source_url")
                || loweredKeys.contains("sourceurl")
                || loweredKeys.contains("canonical_url")
                || loweredKeys.contains("canonicalurl")
                || loweredKeys.contains("link")
                || loweredKeys.contains("href")
            let wrapperKeys = [
                "library_items", "items", "articles", "bookmarks", "entries", "data",
                "library", "documents", "highlights", "books", "saved", "results", "list"
            ]
            for key in wrapperKeys {
                if key == "highlights" && hasEntryIdentity {
                    continue
                }
                guard let value = dict[key] else { continue }
                if let arr = value as? [[String: Any]] {
                    return arr
                }
                if let nestedMap = value as? [String: [String: Any]] {
                    return Array(nestedMap.values)
                }
                if let nestedDict = value as? [String: Any] {
                    let extracted = extractObjectArray(from: nestedDict)
                    if !extracted.isEmpty {
                        return extracted
                    }
                }
            }
            // Fallback: single entry object.
            return [dict]
        }
        return []
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private static func extractAuthor(from dict: [String: Any]) -> String? {
        if let direct = firstString(in: dict, keys: ["author", "book_author", "bookauthor", "byline", "creator"]) {
            return direct
        }
        if let authorList = dict["authors"] as? [String] {
            let joined = authorList
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            return joined.isEmpty ? nil : joined
        }
        if let authorStr = dict["authors"] as? String {
            let trimmed = authorStr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func extractTags(from dict: [String: Any]) -> [String] {
        var tags: [String] = []
        for key in ["tags", "labels", "folders", "categories"] {
            guard let raw = dict[key] else { continue }
            if let list = raw as? [String] {
                for item in list {
                    let clean = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty && !tags.contains(clean) {
                        tags.append(clean)
                    }
                }
            } else if let str = raw as? String {
                for piece in str.components(separatedBy: CharacterSet(charactersIn: ",;|")) {
                    let clean = piece.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty && !tags.contains(clean) {
                        tags.append(clean)
                    }
                }
            } else if let objects = raw as? [[String: Any]] {
                for obj in objects {
                    let name = (obj["name"] as? String) ?? (obj["label"] as? String) ?? ""
                    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty && !tags.contains(clean) {
                        tags.append(clean)
                    }
                }
            } else if let tagMap = raw as? [String: Any] {
                for tagKey in tagMap.keys {
                    let clean = tagKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty && !tags.contains(clean) {
                        tags.append(clean)
                    }
                }
            }
        }
        return tags
    }

    private static func extractDate(from dict: [String: Any]) -> Date? {
        for key in [
            "saved_at", "savedat", "created_at", "createdat",
            "published_at", "publishedat", "time_added", "updated_at", "highlighted_at", "date"
        ] {
            guard let raw = dict[key] else { continue }
            if let str = raw as? String, let parsed = BookmarkCSVParser.parseFlexibleDate(str) {
                return parsed
            }
            if !(raw is Bool), let seconds = (raw as? Double) ?? (raw as? Int).map(Double.init) {
                if seconds > 100_000 {
                    let normalized = seconds > 10_000_000_000 ? seconds / 1000.0 : seconds
                    return Date(timeIntervalSince1970: normalized)
                }
            }
        }
        return nil
    }

    private static func extractHighlights(
        from dict: [String: Any],
        defaultNote: String,
        defaultDate: Date?
    ) -> [ImportedHighlight] {
        var highlights: [ImportedHighlight] = []

        for key in ["highlights", "annotations"] {
            if let strList = dict[key] as? [String] {
                for quote in strList {
                    let clean = quote.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        highlights.append(ImportedHighlight(quotedText: clean, createdAt: defaultDate))
                    }
                }
            } else if let objList = dict[key] as? [[String: Any]] {
                for rawObj in objList {
                    let lowered = Dictionary(
                        rawObj.map { ($0.key.lowercased(), $0.value) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let quote = firstString(in: lowered, keys: [
                        "text", "quote", "quoted_text", "quotedtext", "content", "highlight", "selection"
                    ]) ?? ""
                    guard !quote.isEmpty else { continue }
                    let hNote = firstString(in: lowered, keys: ["note", "notebody", "note_body", "annotation", "comment"]) ?? ""
                    let hLoc: String? = {
                        if let str = firstString(in: lowered, keys: ["location", "position", "page"]) {
                            return str
                        }
                        if let rawLoc = lowered["location"], !(rawLoc is Bool) {
                            if let intVal = rawLoc as? Int {
                                return String(intVal)
                            }
                            if let dblVal = rawLoc as? Double {
                                return String(Int(dblVal))
                            }
                        }
                        return nil
                    }()
                    let hDate = extractDate(from: lowered) ?? defaultDate
                    highlights.append(
                        ImportedHighlight(
                            quotedText: quote,
                            noteBody: hNote,
                            location: hLoc,
                            createdAt: hDate
                        )
                    )
                }
            }
        }

        if highlights.isEmpty,
           let flatQuote = firstString(in: dict, keys: ["highlight", "quote", "quoted_text", "selection", "text"]) {
            let flatLoc: String? = {
                if let str = firstString(in: dict, keys: ["location", "position", "page"]) {
                    return str
                }
                if let rawLoc = dict["location"], !(rawLoc is Bool) {
                    if let intVal = rawLoc as? Int {
                        return String(intVal)
                    }
                    if let dblVal = rawLoc as? Double {
                        return String(Int(dblVal))
                    }
                }
                return nil
            }()
            highlights.append(
                ImportedHighlight(
                    quotedText: flatQuote,
                    noteBody: defaultNote,
                    location: flatLoc,
                    createdAt: defaultDate
                )
            )
        }

        return highlights
    }
}

// MARK: - Local Document Parser (PDF, TXT, Markdown, HTML, EPUB)

public enum LocalDocumentParser {
    /// Directory where imported local PDF binaries are preserved for native viewing.
    public static func storedPDFDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent("PDFs", isDirectory: true)
    }

    /// Resolves a preserved local PDF file URL from its canonical `readerpod://local-pdf/<id>.pdf` URL.
    public static func localPDFURL(forCanonicalURL canonicalURL: String) -> URL? {
        guard let url = URL(string: canonicalURL),
              url.scheme?.lowercased() == "readerpod",
              url.host?.lowercased() == "local-pdf" else {
            return nil
        }
        let fileName = url.lastPathComponent
        guard !fileName.isEmpty, fileName.lowercased().hasSuffix(".pdf") else {
            return nil
        }
        return storedPDFDirectory()?.appendingPathComponent(fileName)
    }

    /// Extracts page-by-page text from a real PDF using `PDFKit.PDFDocument`, preserves a local copy
    /// in `Application Support/ReaderPod/PDFs/<id>.pdf`, and emits a `.pdf`-suffixed canonical URL.
    public static func parsePDF(at url: URL) throws -> ImportedLibraryEntry {
        let filename = url.deletingPathExtension().lastPathComponent
        let rawData = try? Data(contentsOf: url)
        let document: PDFDocument
        if let rawData, let parsedFromData = PDFDocument(data: rawData) {
            document = parsedFromData
        } else if let parsedFromURL = PDFDocument(url: url) {
            document = parsedFromURL
        } else {
            throw FileImportError.invalidPDF(url.lastPathComponent)
        }
        guard !document.isLocked else {
            throw FileImportError.lockedPDF(url.lastPathComponent)
        }

        let attrs = document.documentAttributes
        let metaTitle = (attrs?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let metaAuthor = (attrs?[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let title = (metaTitle?.isEmpty == false ? (metaTitle ?? cleanFilenameTitle(filename)) : cleanFilenameTitle(filename))
        let author = (metaAuthor?.isEmpty == false ? metaAuthor : nil)

        var blocks: [ContentBlock] = []
        var position = 0
        let pageCount = document.pageCount

        for pageIndex in 0..<pageCount {
            guard let page = document.page(at: pageIndex),
                  let rawText = page.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawText.isEmpty else {
                continue
            }

            if pageCount > 1 {
                let pageHeading = "Page \(pageIndex + 1)"
                blocks.append(
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: position, plainText: pageHeading),
                        position: position,
                        blockType: "heading",
                        level: 2,
                        plainText: pageHeading
                    )
                )
                position += 1
            }

            let paragraphs = splitIntoCleanParagraphs(rawText)
            for paragraph in paragraphs {
                blocks.append(
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: position, plainText: paragraph),
                        position: position,
                        blockType: "paragraph",
                        plainText: paragraph
                    )
                )
                position += 1
            }
        }

        if blocks.isEmpty {
            let notice = "Imported PDF \"\(url.lastPathComponent)\" (\(pageCount) page\(pageCount == 1 ? "" : "s")). No selectable text layer was detected in this PDF."
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: notice),
                    position: 0,
                    blockType: "paragraph",
                    plainText: notice
                )
            )
        }

        let slug = makeSlug(from: filename)
        let shortHash: String = {
            if let rawData, !rawData.isEmpty {
                let digest = SHA256.hash(data: rawData)
                return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
            }
            return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        }()
        let storedFilename = "\(slug)-\(shortHash).pdf"
        if let pdfData = rawData, !pdfData.isEmpty, let pdfDir = storedPDFDirectory() {
            do {
                try FileManager.default.createDirectory(at: pdfDir, withIntermediateDirectories: true)
                let destination = pdfDir.appendingPathComponent(storedFilename)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try pdfData.write(to: destination, options: .atomic)
                }
            } catch {
                // Keep text import working even if local binary archival encounters a filesystem error.
                _ = error
            }
        }

        return ImportedLibraryEntry(
            title: title,
            author: author,
            domain: "local.pdf",
            sourceURL: "readerpod://local-pdf/\(storedFilename)",
            tags: ["pdf", "imported"],
            note: "",
            blocks: blocks,
            highlights: [],
            publishedAt: Date()
        )
    }

    /// Parses plain text into paragraph `ContentBlock`s.
    public static func parsePlainText(_ text: String, fallbackTitle: String) -> ImportedLibraryEntry {
        let normalized = normalizeNewlines(stripBOM(text))
        let paragraphs = splitIntoCleanParagraphs(normalized)

        var title = cleanFilenameTitle(fallbackTitle)
        var bodyParagraphs = paragraphs
        if let first = paragraphs.first, first.count <= 120, !first.hasSuffix("."), paragraphs.count > 1 {
            title = first
            bodyParagraphs = Array(paragraphs.dropFirst())
        }

        let blocks = bodyParagraphs.enumerated().map { idx, paragraph in
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: idx, plainText: paragraph),
                position: idx,
                blockType: "paragraph",
                plainText: paragraph
            )
        }

        return ImportedLibraryEntry(
            title: title,
            author: nil,
            domain: "local.text",
            sourceURL: "readerpod://local/txt/\(makeSlug(from: title))",
            tags: ["imported"],
            note: "",
            blocks: blocks,
            highlights: [],
            publishedAt: Date()
        )
    }

    /// Parses Markdown into headings, quotes, code blocks, dividers, and paragraphs.
    public static func parseMarkdown(_ text: String, fallbackTitle: String) -> ImportedLibraryEntry {
        let normalized = normalizeNewlines(stripBOM(text))
        let lines = normalized.components(separatedBy: "\n")

        var detectedTitle: String? = nil
        var blocks: [ContentBlock] = []
        var paragraphBuffer: [String] = []
        var codeBuffer: [String] = []
        var inCodeFence = false
        var position = 0

        func flushParagraph() {
            let joined = paragraphBuffer.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            paragraphBuffer.removeAll()
            guard !joined.isEmpty else { return }
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: position, plainText: joined),
                    position: position,
                    blockType: "paragraph",
                    plainText: joined
                )
            )
            position += 1
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inCodeFence {
                    let codeText = codeBuffer.joined(separator: "\n")
                    codeBuffer.removeAll()
                    inCodeFence = false
                    if !codeText.isEmpty {
                        blocks.append(
                            ContentBlock(
                                locatorID: LocatorBuilder.blockLocator(position: position, plainText: codeText),
                                position: position,
                                blockType: "code",
                                plainText: codeText
                            )
                        )
                        position += 1
                    }
                } else {
                    flushParagraph()
                    inCodeFence = true
                }
                continue
            }

            if inCodeFence {
                codeBuffer.append(rawLine)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                blocks.append(
                    ContentBlock(
                        locatorID: LocatorBuilder.blockLocator(position: position, plainText: "---"),
                        position: position,
                        blockType: "divider",
                        plainText: "---"
                    )
                )
                position += 1
                continue
            }

            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                let level = min(6, hashes.count)
                let afterHashes = trimmed.dropFirst(hashes.count)
                if afterHashes.first == " " {
                    flushParagraph()
                    let headingText = afterHashes.trimmingCharacters(in: .whitespaces)
                    if level == 1 && detectedTitle == nil {
                        detectedTitle = headingText
                    } else if !headingText.isEmpty {
                        blocks.append(
                            ContentBlock(
                                locatorID: LocatorBuilder.blockLocator(position: position, plainText: headingText),
                                position: position,
                                blockType: "heading",
                                level: level,
                                plainText: headingText
                            )
                        )
                        position += 1
                    }
                    continue
                }
            }

            if trimmed.hasPrefix("> ") {
                flushParagraph()
                let quoteText = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !quoteText.isEmpty {
                    blocks.append(
                        ContentBlock(
                            locatorID: LocatorBuilder.blockLocator(position: position, plainText: quoteText),
                            position: position,
                            blockType: "quote",
                            plainText: quoteText
                        )
                    )
                    position += 1
                }
                continue
            }

            paragraphBuffer.append(trimmed)
        }

        if inCodeFence && !codeBuffer.isEmpty {
            let codeText = codeBuffer.joined(separator: "\n")
            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: position, plainText: codeText),
                    position: position,
                    blockType: "code",
                    plainText: codeText
                )
            )
        } else {
            flushParagraph()
        }

        let title = detectedTitle ?? cleanFilenameTitle(fallbackTitle)
        return ImportedLibraryEntry(
            title: title,
            author: nil,
            domain: "local.markdown",
            sourceURL: "readerpod://local/markdown/\(makeSlug(from: title))",
            tags: ["markdown", "imported"],
            note: "",
            blocks: blocks,
            highlights: [],
            publishedAt: Date()
        )
    }

    /// Parses an HTML document cleanly by stripping scripts/styles/tags into paragraphs.
    public static func parseHTML(_ html: String, fallbackTitle: String) -> ImportedLibraryEntry {
        var working = stripBOM(html)

        // Extract <title> before stripping head/tags.
        var extractedTitle: String? = nil
        if let match = working.firstMatch(of: #/<title[^>]*>([\s\S]*?)</title>/#.ignoresCase()) {
            let raw = decodeHTMLEntities(String(match.output.1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                extractedTitle = raw
            }
        }

        // Remove non-content blocks.
        let removeRegexes: [Regex<Substring>] = [
            #/<script[\s\S]*?</script>/#.ignoresCase(),
            #/<style[\s\S]*?</style>/#.ignoresCase(),
            #/<noscript[\s\S]*?</noscript>/#.ignoresCase(),
            #/<svg[\s\S]*?</svg>/#.ignoresCase(),
            #/<head[\s\S]*?</head>/#.ignoresCase()
        ]
        for regex in removeRegexes {
            working = working.replacing(regex, with: "\n\n")
        }

        // Turn block boundaries into double newlines.
        let blockBoundaryRegex = #/</?(?:p|div|section|article|blockquote|li|tr|h[1-6]|br|hr)[^>]*>/#.ignoresCase()
        working = working.replacing(blockBoundaryRegex, with: "\n\n")

        let stripped = decodeHTMLEntities(stripHTMLTags(working))
        let paragraphs = splitIntoCleanParagraphs(normalizeNewlines(stripped))

        let blocks = paragraphs.enumerated().map { idx, paragraph in
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: idx, plainText: paragraph),
                position: idx,
                blockType: "paragraph",
                plainText: paragraph
            )
        }

        let title = extractedTitle ?? cleanFilenameTitle(fallbackTitle)
        return ImportedLibraryEntry(
            title: title,
            author: nil,
            domain: "local.html",
            sourceURL: "readerpod://local/html/\(makeSlug(from: title))",
            tags: ["html", "imported"],
            note: "",
            blocks: blocks,
            highlights: [],
            publishedAt: Date()
        )
    }

    /// Extracts real chapters, metadata, and paragraphs from an `.epub` archive using Apple's
    /// built-in `Compression` framework (ZIP Central Directory + raw DEFLATE decompression ->
    /// `META-INF/container.xml` -> OPF `<metadata>` & `<spine>` -> XHTML chapters).
    public static func parseEPUB(at url: URL) throws -> ImportedLibraryEntry {
        let resourceValues = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let archiveData = try? Data(contentsOf: url, options: .mappedIfSafe), !archiveData.isEmpty else {
            throw FileImportError.emptyFile(url.lastPathComponent)
        }

        let fallbackTitle = cleanFilenameTitle(url.deletingPathExtension().lastPathComponent)

        guard let zip = MinimalZIPArchive(data: archiveData) else {
            throw FileImportError.invalidEPUB(url.lastPathComponent)
        }

        // Check for real content DRM (ignoring standard EPUB font obfuscation) and fail closed
        // immediately so AES ciphertext is never decoded as UTF-16/Latin-1 mojibake.
        let isDRMProtected: Bool = {
            guard let encryptionData = zip.extractData(forPath: "META-INF/encryption.xml"),
                  let encryptionXML = decodeUTF8OrLatin1(encryptionData) else {
                return false
            }
            return EPUBPackageParser.hasContentDRM(in: encryptionXML)
        }()
        if isDRMProtected {
            throw FileImportError.drmProtectedEPUB(url.lastPathComponent)
        }

        // Resolve OPF path from META-INF/container.xml (or first .opf entry as fallback).
        let opfPath: String? = {
            if let containerData = zip.extractData(forPath: "META-INF/container.xml"),
               let containerXML = decodeUTF8OrLatin1(containerData),
               let rootPath = EPUBPackageParser.parseContainerOPFPath(containerXML) {
                return rootPath
            }
            return zip.firstPath(withExtension: "opf")
        }()

        let opfMeta: EPUBPackageMetadata? = {
            guard let opfPath,
                  let opfData = zip.extractData(forPath: opfPath),
                  let opfXML = decodeUTF8OrLatin1(opfData) else {
                return nil
            }
            return EPUBPackageParser.parseOPF(opfXML, opfPath: opfPath)
        }()

        let resolvedTitle = (opfMeta?.title?.isEmpty == false)
            ? (opfMeta?.title ?? fallbackTitle)
            : fallbackTitle
        let resolvedAuthor = (opfMeta?.author?.isEmpty == false) ? opfMeta?.author : nil

        let chapterPaths: [String] = {
            if let opfMeta, !opfMeta.spinePaths.isEmpty {
                return opfMeta.spinePaths
            }
            return zip.contentHTMLPaths()
        }()

        var blocks: [ContentBlock] = []
        var position = 0
        let maxBlocks = 1500
        let maxChapters = 250

        for chapterPath in chapterPaths.prefix(maxChapters) {
            guard blocks.count < maxBlocks else { break }
            guard let chapterData = zip.extractData(forPath: chapterPath),
                  let chapterHTML = decodeUTF8OrLatin1(chapterData) else {
                continue
            }

            let chapterBlocks = EPUBPackageParser.extractBlocks(
                fromXHTML: chapterHTML,
                startingAt: position,
                maxBlocks: maxBlocks - blocks.count
            )
            guard !chapterBlocks.isEmpty else { continue }
            blocks.append(contentsOf: chapterBlocks)
            position += chapterBlocks.count
        }

        guard !blocks.isEmpty else {
            throw FileImportError.emptyFile(url.lastPathComponent)
        }

        let slug = makeSlug(from: url.deletingPathExtension().lastPathComponent)
        return ImportedLibraryEntry(
            title: resolvedTitle,
            author: resolvedAuthor,
            domain: "local.epub",
            sourceURL: "readerpod://local/epub/\(slug).epub",
            tags: ["epub", "imported"],
            note: "",
            blocks: blocks,
            highlights: [],
            publishedAt: resourceValues?.contentModificationDate ?? Date()
        )
    }
}

// MARK: - Dependency-Free ZIP & EPUB Package Extraction (`Compression`)

private struct MinimalZIPArchive {
    struct Entry {
        let path: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let data: Data
    private let entries: [Entry]
    private let entriesByLowerPath: [String: Entry]

    init?(data: Data) {
        guard data.count >= 22 else { return nil }
        // Confirm ZIP signature at start (local file header or empty archive EOCD).
        let sig0 = Self.readUInt32(data, at: 0)
        guard sig0 == 0x04034b50 || sig0 == 0x06054b50 else { return nil }

        guard let eocdOffset = Self.findEOCDOffset(in: data) else { return nil }
        let entryCount = Int(Self.readUInt16(data, at: eocdOffset + 10))
        let cdSize = Int(Self.readUInt32(data, at: eocdOffset + 12))
        let cdOffset = Int(Self.readUInt32(data, at: eocdOffset + 16))
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocdOffset else { return nil }

        var parsedEntries: [Entry] = []
        parsedEntries.reserveCapacity(min(entryCount, 2048))
        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize

        while cursor + 46 <= cdEnd {
            let sig = Self.readUInt32(data, at: cursor)
            guard sig == 0x02014b50 else { break }

            let compressionMethod = Self.readUInt16(data, at: cursor + 10)
            let compressedSize = Int(Self.readUInt32(data, at: cursor + 20))
            let uncompressedSize = Int(Self.readUInt32(data, at: cursor + 24))
            let fileNameLen = Int(Self.readUInt16(data, at: cursor + 28))
            let extraLen = Int(Self.readUInt16(data, at: cursor + 30))
            let commentLen = Int(Self.readUInt16(data, at: cursor + 32))
            let localHeaderOffset = Int(Self.readUInt32(data, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + fileNameLen
            guard nameEnd <= cdEnd else { break }

            let nameData = data.subdata(in: nameStart..<nameEnd)
            let rawName = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""
            let normalizedPath = Self.normalizePath(rawName)
            if !normalizedPath.isEmpty && !normalizedPath.hasSuffix("/") {
                parsedEntries.append(
                    Entry(
                        path: normalizedPath,
                        compressionMethod: compressionMethod,
                        compressedSize: compressedSize,
                        uncompressedSize: uncompressedSize,
                        localHeaderOffset: localHeaderOffset
                    )
                )
            }
            cursor = nameEnd + extraLen + commentLen
        }

        guard !parsedEntries.isEmpty else { return nil }
        self.data = data
        self.entries = parsedEntries
        var lookup: [String: Entry] = [:]
        for entry in parsedEntries {
            lookup[entry.path.lowercased()] = entry
        }
        self.entriesByLowerPath = lookup
    }

    func firstPath(withExtension ext: String) -> String? {
        let suffix = ".\(ext.lowercased())"
        return entries.first(where: { $0.path.lowercased().hasSuffix(suffix) })?.path
    }

    func contentHTMLPaths() -> [String] {
        entries
            .map(\.path)
            .filter { path in
                let lower = path.lowercased()
                return lower.hasSuffix(".xhtml") || lower.hasSuffix(".html") || lower.hasSuffix(".htm")
            }
            .sorted()
    }

    func extractData(forPath path: String) -> Data? {
        let normalized = Self.normalizePath(path)
        let decoded = Self.normalizePath(normalized.removingPercentEncoding ?? normalized)
        guard let entry = entriesByLowerPath[normalized.lowercased()]
            ?? entriesByLowerPath[decoded.lowercased()] else {
            return nil
        }

        let maxCompressedBytes = 16 * 1024 * 1024
        let maxUncompressedBytes = 32 * 1024 * 1024
        guard entry.compressedSize >= 0,
              entry.compressedSize <= maxCompressedBytes,
              entry.uncompressedSize >= 0,
              entry.uncompressedSize <= maxUncompressedBytes else {
            return nil
        }

        let localOffset = entry.localHeaderOffset
        guard localOffset >= 0, localOffset + 30 <= data.count else { return nil }
        guard Self.readUInt32(data, at: localOffset) == 0x04034b50 else { return nil }

        let localNameLen = Int(Self.readUInt16(data, at: localOffset + 26))
        let localExtraLen = Int(Self.readUInt16(data, at: localOffset + 28))
        let dataStart = localOffset + 30 + localNameLen + localExtraLen
        let dataEnd = dataStart + entry.compressedSize
        guard dataStart >= 0, dataEnd >= dataStart, dataEnd <= data.count else { return nil }

        let payload = data.subdata(in: dataStart..<dataEnd)
        switch entry.compressionMethod {
        case 0:
            guard payload.count <= maxUncompressedBytes else { return nil }
            return payload
        case 8:
            return Self.inflateRawDeflate(payload, maxOutputBytes: maxUncompressedBytes)
        default:
            return nil
        }
    }

    private static func findEOCDOffset(in data: Data) -> Int? {
        let minOffset = max(0, data.count - 65_557)
        var pos = data.count - 22
        while pos >= minOffset {
            if readUInt32(data, at: pos) == 0x06054b50 {
                let commentLen = Int(readUInt16(data, at: pos + 20))
                if pos + 22 + commentLen <= data.count {
                    return pos
                }
            }
            pos -= 1
        }
        return nil
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else { return 0 }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func normalizePath(_ raw: String) -> String {
        let slashFixed = raw.replacingOccurrences(of: "\\", with: "/")
        let withoutFragment = slashFixed.split(separator: "#", maxSplits: 1).first.map(String.init) ?? slashFixed
        var parts: [String] = []
        for component in withoutFragment.split(separator: "/") {
            if component == "." || component.isEmpty {
                continue
            } else if component == ".." {
                if !parts.isEmpty {
                    parts.removeLast()
                }
            } else {
                parts.append(String(component))
            }
        }
        return parts.joined(separator: "/")
    }

    /// Decompresses a raw RFC-1951 DEFLATE stream using Apple's `Compression` framework.
    private static func inflateRawDeflate(_ compressed: Data, maxOutputBytes: Int = 16 * 1024 * 1024) -> Data? {
        guard !compressed.isEmpty else { return Data() }
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        memset(streamPtr, 0, MemoryLayout<compression_stream>.size)

        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(streamPtr) }

        let chunkSize = 65_536
        var output = Data()
        var dstBuffer = [UInt8](repeating: 0, count: chunkSize)

        let succeeded: Bool = compressed.withUnsafeBytes { rawSrc in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return false }
            streamPtr.pointee.src_ptr = srcBase
            streamPtr.pointee.src_size = compressed.count

            while true {
                let status: compression_status = dstBuffer.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return COMPRESSION_STATUS_ERROR }
                    streamPtr.pointee.dst_ptr = dstBase
                    streamPtr.pointee.dst_size = chunkSize
                    return compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunkSize - streamPtr.pointee.dst_size
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        return false
                    }
                    output.append(dstBuffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    return true
                }
                if status != COMPRESSION_STATUS_OK {
                    return false
                }
                if produced == 0 && streamPtr.pointee.src_size == 0 {
                    return !output.isEmpty
                }
            }
        }
        return succeeded ? output : nil
    }
}

private struct EPUBPackageMetadata {
    let title: String?
    let author: String?
    let spinePaths: [String]
}

private enum EPUBPackageParser {
    static func hasContentDRM(in encryptionXML: String) -> Bool {
        let blockRegex = #/<(?:[a-z0-9_-]+:)?EncryptedData\b[\s\S]*?</(?:[a-z0-9_-]+:)?EncryptedData>/#.ignoresCase()
        let matches = encryptionXML.matches(of: blockRegex)
        if matches.isEmpty {
            return false
        }
        let fontExts = [".ttf", ".otf", ".woff", ".woff2", ".eot"]
        for match in matches {
            let block = String(match.output).lowercased()
            if block.contains("idpf.org/2008/embedding") || block.contains("ns.adobe.com/pdf/enc#rc") {
                continue
            }
            if let uriMatch = block.firstMatch(of: #/uri\s*=\s*["']([^"']+)["']/#.ignoresCase()) {
                let uri = String(uriMatch.output.1).lowercased()
                if fontExts.contains(where: { uri.hasSuffix($0) }) {
                    continue
                }
            }
            return true
        }
        return false
    }

    static func parseContainerOPFPath(_ containerXML: String) -> String? {
        if let match = containerXML.firstMatch(of: #/full-path\s*=\s*["']([^"']+)["']/#.ignoresCase()) {
            let path = decodeHTMLEntities(String(match.output.1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty {
                return path
            }
        }
        return nil
    }

    static func parseOPF(_ opfXML: String, opfPath: String) -> EPUBPackageMetadata {
        let baseDir: String = {
            let normalized = opfPath.replacingOccurrences(of: "\\", with: "/")
            guard let slashIdx = normalized.lastIndex(of: "/") else { return "" }
            return String(normalized[...slashIdx])
        }()

        let delegate = OPFXMLDelegate()
        if let data = opfXML.data(using: .utf8) {
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            _ = parser.parse()
        }

        let orderedIDRefs = delegate.linearSpineIDRefs.isEmpty
            ? delegate.allSpineIDRefs
            : delegate.linearSpineIDRefs

        var spinePaths: [String] = []
        var seenPaths = Set<String>()
        for idref in orderedIDRefs {
            guard let item = delegate.manifest[idref] else { continue }
            // Split fragment (#) and query (?) BEFORE percent-decoding so filenames containing `%23` aren't truncated.
            let withoutFragment = item.href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? item.href
            let withoutQuery = withoutFragment.split(separator: "?", maxSplits: 1).first.map(String.init) ?? withoutFragment
            let cleanHref = (withoutQuery.removingPercentEncoding ?? withoutQuery)
                .replacingOccurrences(of: "\\", with: "/")
            let lowerType = item.mediaType.lowercased()
            let lowerHref = cleanHref.lowercased()
            let isTextDocument = lowerType.contains("xhtml")
                || lowerType.contains("html")
                || lowerHref.hasSuffix(".xhtml")
                || lowerHref.hasSuffix(".html")
                || lowerHref.hasSuffix(".htm")
                || lowerHref.hasSuffix(".xml")
            guard isTextDocument else { continue }

            let joined: String
            if cleanHref.hasPrefix("/") {
                joined = String(cleanHref.drop(while: { $0 == "/" }))
            } else {
                joined = baseDir.isEmpty ? cleanHref : "\(baseDir)\(cleanHref)"
            }
            if seenPaths.insert(joined.lowercased()).inserted {
                spinePaths.append(joined)
            }
        }

        let joinedAuthors = delegate.authors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")

        return EPUBPackageMetadata(
            title: delegate.title?.trimmingCharacters(in: .whitespacesAndNewlines),
            author: joinedAuthors.isEmpty ? nil : joinedAuthors,
            spinePaths: spinePaths
        )
    }

    private final class OPFXMLDelegate: NSObject, XMLParserDelegate {
        struct ManifestItem {
            let href: String
            let mediaType: String
        }

        var title: String?
        var authors: [String] = []
        var manifest: [String: ManifestItem] = [:]
        var linearSpineIDRefs: [String] = []
        var allSpineIDRefs: [String] = []

        private var activeMetadataTag: String?
        private var textBuffer: String = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let localName = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            let attrs = Dictionary(
                attributeDict.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) },
                uniquingKeysWith: { first, _ in first }
            )

            switch localName {
            case "title", "creator":
                activeMetadataTag = localName
                textBuffer = ""
            case "item":
                if let id = attrs["id"], !id.isEmpty, let href = attrs["href"], !href.isEmpty {
                    manifest[id] = ManifestItem(href: href, mediaType: attrs["media-type"] ?? "")
                }
            case "itemref":
                if let idref = attrs["idref"], !idref.isEmpty {
                    allSpineIDRefs.append(idref)
                    if attrs["linear"]?.lowercased() != "no" {
                        linearSpineIDRefs.append(idref)
                    }
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if activeMetadataTag != nil {
                textBuffer.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let localName = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            guard activeMetadataTag == localName else { return }
            let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                if localName == "title" && title == nil {
                    title = value
                } else if localName == "creator" && !authors.contains(value) {
                    authors.append(value)
                }
            }
            activeMetadataTag = nil
            textBuffer = ""
        }
    }

    static func extractBlocks(fromXHTML xhtml: String, startingAt startPos: Int, maxBlocks: Int) -> [ContentBlock] {
        guard maxBlocks > 0 else { return [] }
        var working = stripBOM(xhtml)

        let removeRegexes: [Regex<Substring>] = [
            #/<!--[\s\S]*?-->/#,
            #/<head\b[\s\S]*?</head>/#.ignoresCase(),
            #/<script\b[\s\S]*?</script>/#.ignoresCase(),
            #/<style\b[\s\S]*?</style>/#.ignoresCase(),
            #/<noscript\b[\s\S]*?</noscript>/#.ignoresCase(),
            #/<svg\b[\s\S]*?</svg>/#.ignoresCase()
        ]
        for regex in removeRegexes {
            working = working.replacing(regex, with: "\n\n")
        }

        // Preserve headings, blockquotes, and list items in document order.
        working = working.replacing(#/<h([1-4])\b[^>]*>([\s\S]*?)</h\1>/#.ignoresCase()) { match in
            let level = String(match.output.1)
            let inner = String(match.output.2)
            return "\n\n@@EPUB_H\(level)@@\(inner)\n\n"
        }
        working = working.replacing(#/<blockquote\b[^>]*>([\s\S]*?)</blockquote>/#.ignoresCase()) { match in
            let inner = String(match.output.1)
                .replacing(#/</?(?:p|div|br)[^>]*>/#.ignoresCase(), with: " ")
            return "\n\n@@EPUB_QUOTE@@\(inner)\n\n"
        }
        working = working.replacing(#/<li\b[^>]*>([\s\S]*?)</li>/#.ignoresCase()) { match in
            let inner = String(match.output.1)
                .replacing(#/</?(?:p|div|br)[^>]*>/#.ignoresCase(), with: " ")
            return "\n\n@@EPUB_LIST@@\(inner)\n\n"
        }

        let blockBoundaryRegex = #/</?(?:p|div|section|article|header|footer|aside|main|tr|br|hr|dt|dd|figcaption)[^>]*>/#.ignoresCase()
        working = working.replacing(blockBoundaryRegex, with: "\n\n")

        let stripped = decodeHTMLEntities(stripHTMLTags(working))
        let rawChunks = normalizeNewlines(stripped).components(separatedBy: "\n\n")

        var blocks: [ContentBlock] = []
        var position = startPos
        var previousText = ""

        for rawChunk in rawChunks {
            guard blocks.count < maxBlocks else { break }
            let collapsed = rawChunk
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collapsed.isEmpty else { continue }

            let blockType: String
            let level: Int?
            let text: String

            if let hMatch = collapsed.firstMatch(of: #/^@@EPUB_H([1-4])@@\s*(.+)$/#) {
                blockType = "heading"
                level = Int(hMatch.output.1) ?? 2
                text = String(hMatch.output.2).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if collapsed.hasPrefix("@@EPUB_QUOTE@@") {
                blockType = "quote"
                level = nil
                text = String(collapsed.dropFirst("@@EPUB_QUOTE@@".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if collapsed.hasPrefix("@@EPUB_LIST@@") {
                blockType = "list_item"
                level = nil
                text = String(collapsed.dropFirst("@@EPUB_LIST@@".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                blockType = "paragraph"
                level = nil
                text = collapsed
                    .replacing(#/@@EPUB_H[1-4]@@/#, with: "")
                    .replacingOccurrences(of: "@@EPUB_QUOTE@@", with: "")
                    .replacingOccurrences(of: "@@EPUB_LIST@@", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            guard !text.isEmpty, text != previousText else { continue }
            previousText = text

            blocks.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: position, plainText: text),
                    position: position,
                    blockType: blockType,
                    level: level,
                    plainText: text
                )
            )
            position += 1
        }

        return blocks
    }
}

private func decodeUTF8OrLatin1(_ data: Data) -> String? {
    String(data: data, encoding: .utf8)
        ?? String(data: data, encoding: .utf16)
        ?? String(data: data, encoding: .isoLatin1)
}

// MARK: - Unified File Import Service

public enum FileImportService {
    public static var supportedContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .commaSeparatedText, .html, .pdf, .epub, .json, .xml]
        if let opmlType = UTType(filenameExtension: "opml"), !types.contains(opmlType) {
            types.append(opmlType)
        }
        if let markdownType = UTType(filenameExtension: "md"), !types.contains(markdownType) {
            types.append(markdownType)
        }
        return types
    }

    /// Imports a user-selected file from the iOS Files picker with proper security-scoped resource access.
    public static func importFile(at url: URL) throws -> [ImportedLibraryEntry] {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let ext = url.pathExtension.lowercased()
        let fallbackTitle = url.deletingPathExtension().lastPathComponent

        let entries: [ImportedLibraryEntry]
        switch ext {
        case "pdf":
            entries = [try LocalDocumentParser.parsePDF(at: url)]

        case "epub":
            entries = [try LocalDocumentParser.parseEPUB(at: url)]

        case "csv":
            let text = try readTextFile(at: url)
            entries = BookmarkCSVParser.parseCSV(text)

        case "opml":
            let text = try readTextFile(at: url)
            entries = OPMLParser.parse(text)

        case "xml":
            let text = try readTextFile(at: url)
            if OPMLParser.isOPML(text) {
                entries = OPMLParser.parse(text)
            } else if BookmarkCSVParser.isHTMLBookmarks(text) {
                entries = BookmarkCSVParser.parseHTMLBookmarks(text)
            } else {
                entries = OPMLParser.parse(text)
            }

        case "json":
            guard let data = try? Data(contentsOf: url) else {
                throw FileImportError.unreadableFile(url.lastPathComponent)
            }
            entries = JSONBookmarkParser.parse(data)

        case "html", "htm":
            let text = try readTextFile(at: url)
            if BookmarkCSVParser.isHTMLBookmarks(text) {
                entries = BookmarkCSVParser.parseHTMLBookmarks(text)
            } else {
                entries = [LocalDocumentParser.parseHTML(text, fallbackTitle: fallbackTitle)]
            }

        case "md", "markdown":
            let text = try readTextFile(at: url)
            entries = [LocalDocumentParser.parseMarkdown(text, fallbackTitle: fallbackTitle)]

        case "txt", "text", "":
            let text = try readTextFile(at: url)
            if KindleClippingsParser.isKindleClippings(text) {
                entries = KindleClippingsParser.parse(text)
            } else {
                let nonEmptyLineCount = text
                    .components(separatedBy: .newlines)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .count
                let csvCandidate = BookmarkCSVParser.parseCSV(text)
                if csvCandidate.count >= 2 && nonEmptyLineCount > 0 && (csvCandidate.count * 2 >= nonEmptyLineCount) {
                    entries = csvCandidate
                } else {
                    let doc = LocalDocumentParser.parsePlainText(text, fallbackTitle: fallbackTitle)
                    entries = doc.blocks.isEmpty ? [] : [doc]
                }
            }

        default:
            throw FileImportError.unsupportedFileType(ext)
        }

        guard !entries.isEmpty else {
            throw FileImportError.emptyFile(url.lastPathComponent)
        }
        return entries
    }

    private static func readTextFile(at url: URL) throws -> String {
        guard let data = try? Data(contentsOf: url) else {
            throw FileImportError.unreadableFile(url.lastPathComponent)
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        throw FileImportError.unreadableFile(url.lastPathComponent)
    }
}

// MARK: - ReaderPodAppStore File Import Integration

@MainActor
public extension ReaderPodAppStore {
    /// Inserts parsed file import entries (Kindle Clippings, CSV/HTML bookmarks, PDF/EPUB/TXT/MD)
    /// into the Queue and attaches all extracted highlights as `ReaderAnnotation`s.
    @discardableResult
    func importParsedEntries(_ entries: [ImportedLibraryEntry]) -> FileImportSummary {
        var itemsAdded = 0
        var feedsAdded = 0
        var highlightsAdded = 0

        for entry in entries {
            if entry.isFeedSubscription {
                let alreadySubscribed = subscriptions.contains(where: {
                    $0.feedURL.caseInsensitiveCompare(entry.sourceURL) == .orderedSame
                })
                if !alreadySubscribed && subscribeFeed(urlString: entry.sourceURL, title: entry.title) {
                    feedsAdded += 1
                }
                continue
            }

            let isRemoteBookmark = entry.blocks.isEmpty && isHTTPURL(entry.sourceURL)

            if isRemoteBookmark {
                if let result = saveURL(
                    entry.sourceURL,
                    tags: entry.tags,
                    note: entry.note,
                    silentDuplicateBanner: true
                ) {
                    var targetItem = result.item
                    if !result.deduplicated {
                        itemsAdded += 1
                        if let idx = items.firstIndex(where: { $0.id == targetItem.id }) {
                            var didMutate = false
                            if !entry.title.isEmpty {
                                items[idx].title = entry.title
                                didMutate = true
                            }
                            if let author = entry.author, !author.isEmpty, items[idx].authors.isEmpty {
                                items[idx].authors = [author]
                                didMutate = true
                            }
                            if didMutate {
                                targetItem = items[idx]
                                persistImportedItem(targetItem, includeContent: false)
                            }
                        }
                    }

                    for (hIdx, highlight) in entry.highlights.enumerated() {
                        let locator = highlight.blockLocatorID
                            ?? LocatorBuilder.blockLocator(position: hIdx, plainText: highlight.quotedText)
                        let beforeCount = annotations.count
                        upsertAnnotation(
                            item: targetItem,
                            locatorID: locator,
                            quotedText: highlight.quotedText,
                            noteBody: highlight.noteBody,
                            color: .yellow,
                            viewLanguage: "en"
                        )
                        if annotations.count > beforeCount {
                            highlightsAdded += 1
                        }
                    }
                }
                continue
            }

            // Local document or Kindle/Readwise highlights with extracted content blocks.
            let targetItem: LibraryItemViewModel
            if let existing = items.first(where: {
                $0.canonicalURL.caseInsensitiveCompare(entry.sourceURL) == .orderedSame
            }) {
                targetItem = existing
            } else {
                let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
                let totalWords = entry.blocks.reduce(0) { partial, block in
                    partial + block.plainText.split(whereSeparator: \.isWhitespace).count
                }
                let estimatedMinutes = max(1, totalWords / 225)
                let summaryText = entry.blocks.first(where: { $0.blockType == "paragraph" && !$0.plainText.isEmpty })?.plainText
                    ?? entry.blocks.first(where: { !$0.plainText.isEmpty })?.plainText
                    ?? entry.note
                let authorsList: [String] = entry.author.map { [$0] } ?? []

                let created = LibraryItemViewModel(
                    id: UUID().uuidString,
                    articleID: UUID().uuidString,
                    sourceType: .web,
                    canonicalURL: entry.sourceURL,
                    sourceDomain: entry.domain,
                    title: entry.title,
                    authors: authorsList,
                    summary: summaryText,
                    state: .queue,
                    queueOrder: topOrder,
                    isPinned: false,
                    isFavorite: false,
                    tags: entry.tags,
                    note: entry.note,
                    accessState: .publicFull,
                    fallbackReason: nil,
                    importStatus: "ready",
                    estimatedMinutes: estimatedMinutes,
                    publishedAt: entry.publishedAt ?? Date(),
                    savedAt: Date(),
                    progressLocatorID: nil,
                    progressRatio: 0,
                    blocks: entry.blocks,
                    transcriptMetadata: nil,
                    transcriptSegments: []
                )
                items.insert(created, at: 0)
                persistImportedItem(created, includeContent: true)
                itemsAdded += 1
                targetItem = created
            }

            for (hIdx, highlight) in entry.highlights.enumerated() {
                let locator = highlight.blockLocatorID
                    ?? LocatorBuilder.blockLocator(position: hIdx, plainText: highlight.quotedText)
                let beforeCount = annotations.count
                upsertAnnotation(
                    item: targetItem,
                    locatorID: locator,
                    quotedText: highlight.quotedText,
                    noteBody: highlight.noteBody,
                    color: .yellow,
                    viewLanguage: "en"
                )
                if annotations.count > beforeCount {
                    highlightsAdded += 1
                }
            }
        }

        if feedsAdded > 0 && itemsAdded == 0 && highlightsAdded == 0 {
            bannerMessage = "Subscribed to \(feedsAdded) feed\(feedsAdded == 1 ? "" : "s")."
        } else if itemsAdded > 0 || highlightsAdded > 0 || feedsAdded > 0 {
            var parts: [String] = []
            if itemsAdded > 0 {
                parts.append("\(itemsAdded) item\(itemsAdded == 1 ? "" : "s")")
            }
            if highlightsAdded > 0 {
                parts.append("\(highlightsAdded) highlight\(highlightsAdded == 1 ? "" : "s")")
            }
            if feedsAdded > 0 {
                parts.append("\(feedsAdded) feed\(feedsAdded == 1 ? "" : "s")")
            }
            bannerMessage = "Imported \(parts.joined(separator: ", ")) into your library."
        } else if !entries.isEmpty {
            bannerMessage = "All \(entries.count) item\(entries.count == 1 ? "" : "s") \(entries.count == 1 ? "is" : "are") already in your library."
        }
        return FileImportSummary(
            itemsAdded: itemsAdded,
            highlightsAdded: highlightsAdded,
            feedsAdded: feedsAdded
        )
    }
}

// MARK: - Internal Text Utilities

private func stripBOM(_ text: String) -> String {
    if text.hasPrefix("\u{FEFF}") {
        return String(text.dropFirst())
    }
    return text
}

private func normalizeNewlines(_ text: String) -> String {
    text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
}

private func isHTTPURL(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          let scheme = url.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          let host = url.host, !host.isEmpty else {
        return false
    }
    return true
}

private func cleanFilenameTitle(_ raw: String) -> String {
    let cleaned = raw
        .replacingOccurrences(of: "_", with: " ")
        .replacingOccurrences(of: "-", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? "Imported Document" : cleaned
}

private func makeSlug(from text: String) -> String {
    let lowered = text.lowercased()
    let allowed = lowered.map { ch -> Character in
        (ch.isLetter || ch.isNumber) ? ch : "-"
    }
    let collapsed = String(allowed)
        .split(separator: "-")
        .joined(separator: "-")
    return collapsed.isEmpty ? UUID().uuidString.lowercased() : String(collapsed.prefix(64))
}

private func splitIntoCleanParagraphs(_ text: String) -> [String] {
    let rawBlocks = text.components(separatedBy: "\n\n")
    var paragraphs: [String] = []
    for rawBlock in rawBlocks {
        let lines = rawBlock
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { continue }

        // Join wrapped lines cleanly, handling hyphenated line breaks from PDFs.
        var joined = ""
        for line in lines {
            if joined.isEmpty {
                joined = line
            } else if joined.hasSuffix("-") && !joined.hasSuffix("--") {
                joined = String(joined.dropLast()) + line
            } else {
                joined += " " + line
            }
        }
        let cleaned = joined.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            paragraphs.append(cleaned)
        }
    }
    return paragraphs
}

private func stripHTMLTags(_ html: String) -> String {
    html.replacing(/<[^>]+>/, with: "")
}

private func decodeHTMLEntities(_ text: String) -> String {
    var result = text
        .replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .replacingOccurrences(of: "&apos;", with: "'")
        .replacingOccurrences(of: "&nbsp;", with: " ")
        .replacingOccurrences(of: "&mdash;", with: "—")
        .replacingOccurrences(of: "&ndash;", with: "–")

    // Decode numeric decimal entities (e.g. &#8217;) and hex entities (e.g. &#x2019;).
    result = result.replacing(/&#(x?[0-9A-Fa-f]+);/) { match in
        let token = match.output.1
        let scalarValue: UInt32?
        if token.hasPrefix("x") || token.hasPrefix("X") {
            scalarValue = UInt32(token.dropFirst(), radix: 16)
        } else {
            scalarValue = UInt32(token, radix: 10)
        }
        if let value = scalarValue, let scalar = UnicodeScalar(value) {
            return String(Character(scalar))
        }
        return String(match.output.0)
    }
    return result
}

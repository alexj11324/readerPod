import CryptoKit
import Foundation
import PDFKit
import ReaderPodCore
import UniformTypeIdentifiers
import ZIPFoundation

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
    public let canonicalMarkdown: String?
    public let epubLocatorBridge: EPUBLocatorBridge?
    public let pdfOCRReport: PDFOCRDocumentReport?
    var fileSourceType: SourceType? = nil
    var stagedOriginal: LocalDocumentOriginal? = nil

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
        isFeedSubscription: Bool = false,
        canonicalMarkdown: String? = nil,
        epubLocatorBridge: EPUBLocatorBridge? = nil,
        pdfOCRReport: PDFOCRDocumentReport? = nil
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
        self.canonicalMarkdown = canonicalMarkdown
        self.epubLocatorBridge = epubLocatorBridge
        self.pdfOCRReport = pdfOCRReport
    }
}

public enum FileImportError: LocalizedError, Equatable, Sendable {
    case unreadableFile(String)
    case emptyFile(String)
    case unsupportedFileType(String)
    case invalidPDF(String)
    case lockedPDF(String)
    case invalidEPUB(String)
    case drmProtectedEPUB(String)
    case unsafeEPUB(String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let name):
            return "Could not read \"\(name)\". Make sure the file is stored locally and accessible."
        case .emptyFile(let name):
            return "No importable articles, bookmarks, or highlights were found in \"\(name)\"."
        case .unsupportedFileType(let ext):
            return "Unsupported file format (\(ext)). Choose a CSV, HTML, OPML, JSON, PDF, EPUB, TXT, or Markdown file."
        case .invalidPDF(let name):
            return "Could not open \"\(name)\" as a PDF document."
        case .lockedPDF(let name):
            return "\"\(name)\" is password-protected and cannot be imported until unlocked."
        case .invalidEPUB(let name):
            return "\"\(name)\" is not a valid EPUB archive."
        case .drmProtectedEPUB:
            return "This EPUB is DRM-protected and cannot be imported. Use a DRM-free EPUB instead."
        case .unsafeEPUB(_, let reason):
            return reason
        }
    }
}

public struct FileImportSummary: Equatable, Sendable {
    /// New library rows whose local transaction completed.
    public let itemsAdded: Int
    public let highlightsAdded: Int
    public let feedsAdded: Int
    public let itemsAlreadyPresent: Int
    public let feedsAlreadyPresent: Int
    public let itemsNotSaved: Int
    public let itemsWaitingForSync: Int
    public let highlightsNotSaved: Int
    public let detailsNotSaved: Int

    public init(
        itemsAdded: Int, highlightsAdded: Int, feedsAdded: Int = 0,
        itemsAlreadyPresent: Int = 0, feedsAlreadyPresent: Int = 0,
        itemsNotSaved: Int = 0, itemsWaitingForSync: Int = 0,
        highlightsNotSaved: Int = 0, detailsNotSaved: Int = 0
    ) {
        self.itemsAdded = itemsAdded
        self.highlightsAdded = highlightsAdded
        self.feedsAdded = feedsAdded
        self.itemsAlreadyPresent = itemsAlreadyPresent
        self.feedsAlreadyPresent = feedsAlreadyPresent
        self.itemsNotSaved = itemsNotSaved
        self.itemsWaitingForSync = itemsWaitingForSync
        self.highlightsNotSaved = highlightsNotSaved
        self.detailsNotSaved = detailsNotSaved
    }

    public var totalAdded: Int { itemsAdded + highlightsAdded + feedsAdded }
    public var totalAlreadyPresent: Int { itemsAlreadyPresent + feedsAlreadyPresent }
    public var hasUnconfirmed: Bool { itemsNotSaved > 0 || highlightsNotSaved > 0 || detailsNotSaved > 0 }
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
                        blockType: "blockquote",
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
                    blockType: "blockquote",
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
    /// One existing archive for verified owners' original Files imports.
    public static func storedOriginalDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent("PDFs", isDirectory: true)
    }

    /// Resolves a PDF or EPUB original only for the explicitly supplied signed owner.
    public static func localOriginalURL(forCanonicalURL canonicalURL: String, owner: String) -> URL? {
        guard let root = storedOriginalDirectory() else { return nil }
        return try? LocalDocumentOriginal.url(for: canonicalURL, owner: owner, root: root)
    }

    /// Extracts selectable text from a local PDF via `PDFKit.PDFDocument` + `PDFTextLayerPolicy`
    /// (`markdown_v1` / `MarkdownBlockProjector`), preserves the original PDF binary for native
    /// `PDFOriginalDocumentView`, and emits a `.pdf`-suffixed canonical URL.
    public static func parsePDF(at url: URL) throws -> ImportedLibraryEntry {
        let filename = url.deletingPathExtension().lastPathComponent
        let rawData = try? Data(contentsOf: url, options: .mappedIfSafe)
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

        let pageCount = document.pageCount
        var pages: [PDFPageExtractionResult] = []
        pages.reserveCapacity(pageCount)

        for pageIndex in 0..<pageCount {
            let rawText = document.page(at: pageIndex)?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if PDFTextLayerPolicy.hasUsableNativeTextLayer(rawText), let usableText = rawText {
                pages.append(
                    PDFPageExtractionResult(
                        pageIndex: pageIndex,
                        source: .nativeTextLayer,
                        text: usableText
                    )
                )
            } else {
                pages.append(
                    PDFPageExtractionResult(
                        pageIndex: pageIndex,
                        source: .emptyOrUnreadable,
                        text: ""
                    )
                )
            }
        }

        let report = PDFTextLayerPolicy.buildReport(totalPages: pageCount, pages: pages, wasCancelled: false)
        let assembled = PDFTextLayerPolicy.buildCanonicalMarkdownAndBlocks(
            filename: url.lastPathComponent,
            pages: pages,
            report: report
        )
        let storedFilename = localPDFName(rawData, filename: filename)

        var entry = ImportedLibraryEntry(
            title: title,
            author: author,
            domain: "local.pdf",
            sourceURL: "readerpod://local-pdf/\(storedFilename)",
            tags: ["pdf", "imported"],
            note: "",
            blocks: assembled.blocks,
            highlights: [],
            publishedAt: Date(),
            canonicalMarkdown: assembled.markdown,
            pdfOCRReport: report
        )
        entry.fileSourceType = .pdf
        entry.stagedOriginal = try rawData.map { try LocalDocumentOriginal($0) }
        return entry
    }

    /// Hybrid Apple `PDFKit` + on-device `Vision` (`VNRecognizeTextRequest`) PDF importer.
    ///
    /// Preserves selectable native text pages verbatim, runs bounded on-device OCR ONLY on
    /// scanned / image-only pages (zero cloud OCR), preserves the original PDF binary for
    /// `PDFOriginalDocumentView`, and surfaces honest OCR confidence/budget diagnostics.
    public static func parsePDFWithVisionOCR(
        at url: URL,
        configuration: PDFOCRConfiguration = .default,
        ocrEngine: any PDFPageOCREngine = AppleVisionPDFOCREngine()
    ) async throws -> ImportedLibraryEntry {
        try Task.checkCancellation()
        let filename = url.deletingPathExtension().lastPathComponent
        let rawData: Data
        do {
            rawData = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FileImportError.unreadableFile(url.lastPathComponent)
        }

        let extracted: PDFExtractedDocumentResult
        do {
            extracted = try await PDFVisionOCRService.extractDocument(
                fromData: rawData,
                filename: url.lastPathComponent,
                configuration: configuration,
                ocrEngine: ocrEngine
            )
        } catch let pdfError as PDFVisionOCRError {
            switch pdfError {
            case .invalidPDF(let name):
                throw FileImportError.invalidPDF(name)
            case .lockedPDF(let name):
                throw FileImportError.lockedPDF(name)
            case .rasterizationFailed:
                throw FileImportError.invalidPDF(url.lastPathComponent)
            }
        }

        let storedFilename = localPDFName(rawData, filename: filename)
        var entry = ImportedLibraryEntry(
            title: extracted.title,
            author: extracted.author,
            domain: "local.pdf",
            sourceURL: "readerpod://local-pdf/\(storedFilename)",
            tags: ["pdf", "imported"],
            note: "",
            blocks: extracted.blocks,
            highlights: [],
            publishedAt: Date(),
            canonicalMarkdown: extracted.canonicalMarkdown,
            pdfOCRReport: extracted.report
        )
        entry.fileSourceType = .pdf
        entry.stagedOriginal = try LocalDocumentOriginal(rawData)
        return entry
    }

    private static func localPDFName(_ rawData: Data?, filename: String) -> String {
        let slug = makeSlug(from: filename)
        let shortHash: String = {
            if let rawData, !rawData.isEmpty {
                let digest = SHA256.hash(data: rawData)
                return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
            }
            return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        }()
        return "\(slug)-\(shortHash).pdf"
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

    /// Parses Markdown into structured blocks, GFM tables, formulas, lists, images, and inline rich spans
    /// using the canonical `MarkdownBlockProjector` (`swift-markdown` AST).
    public static func parseMarkdown(_ text: String, fallbackTitle: String) -> ImportedLibraryEntry {
        let normalized = normalizeNewlines(stripBOM(text))
        let projected = MarkdownBlockProjector.project(markdown: normalized)
        var blocks = projected.blocks
        var detectedTitle: String?

        if let first = blocks.first,
           first.blockType == "heading",
           first.level == 1,
           !first.plainText.isEmpty {
            detectedTitle = first.plainText
            blocks.removeFirst()
            blocks = blocks.enumerated().map { index, block in
                let seed = !block.plainText.isEmpty
                    ? block.plainText
                    : (block.mediaRef ?? block.blockType)
                return ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: index, plainText: seed),
                    position: index,
                    blockType: block.blockType,
                    level: block.level,
                    plainText: block.plainText,
                    mediaRef: block.mediaRef,
                    richSpans: block.richSpans,
                    tableData: block.tableData
                )
            }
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

    /// Parses a local offline HTML document via `SwiftSoup` (WHATWG HTML5 DOM) ->
    /// `LocalHTMLMarkdownConverter` (`markdown_v1`) -> `MarkdownBlockProjector` (`swift-markdown`).
    ///
    /// Zero custom regex HTML stripping and zero remote Edge upload of private Zone C files.
    public static func parseHTML(_ html: String, fallbackTitle: String) -> ImportedLibraryEntry {
        let cleanedHTML = stripBOM(html)
        let conversion = (try? LocalHTMLSwiftSoupAdapter.projectHTMLToMarkdown(cleanedHTML))
            ?? LocalHTMLConversionResult(title: nil, author: nil, markdown: "")

        let projected = MarkdownBlockProjector.project(markdown: conversion.markdown)
        var blocks = projected.blocks
        var detectedTitle = conversion.title

        if detectedTitle == nil,
           let first = blocks.first,
           first.blockType == "heading",
           first.level == 1,
           !first.plainText.isEmpty {
            detectedTitle = first.plainText
            blocks.removeFirst()
            blocks = blocks.enumerated().map { index, block in
                let seed = !block.plainText.isEmpty
                    ? block.plainText
                    : (block.mediaRef ?? block.blockType)
                return ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: index, plainText: seed),
                    position: index,
                    blockType: block.blockType,
                    level: block.level,
                    plainText: block.plainText,
                    mediaRef: block.mediaRef,
                    richSpans: block.richSpans,
                    tableData: block.tableData
                )
            }
        }

        let title = (detectedTitle?.isEmpty == false ? (detectedTitle ?? cleanFilenameTitle(fallbackTitle)) : cleanFilenameTitle(fallbackTitle))
        return ImportedLibraryEntry(
            title: title,
            author: conversion.author,
            domain: "local.html",
            sourceURL: "readerpod://local/html/\(makeSlug(from: title))",
            tags: ["html", "imported"],
            note: "",
            blocks: blocks,
            highlights: [],
            publishedAt: Date(),
            canonicalMarkdown: conversion.markdown.isEmpty ? nil : conversion.markdown
        )
    }

    /// Extracts chapters, TOC, metadata, canonical `markdown_v1`, and `EPUBLocatorBridge`
    /// from a DRM-free `.epub` archive using `ZIPFoundation` (in-memory zero-disk streaming)
    /// hardened by `EPUBImportSecurityPolicy`.
    public static func parseEPUB(
        at url: URL,
        limits: EPUBSecurityLimits = .default
    ) throws -> ImportedLibraryEntry {
        let resourceValues = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        if let fileSize = resourceValues?.fileSize {
            do {
                try EPUBImportSecurityPolicy.validateArchiveSize(Int64(fileSize), limits: limits)
            } catch let securityError as EPUBSecurityError {
                throw mapEPUBSecurityError(securityError, filename: url.lastPathComponent)
            }
        }

        let archiveData: Data
        do {
            archiveData = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FileImportError.unreadableFile(url.lastPathComponent)
        }
        guard !archiveData.isEmpty else {
            throw FileImportError.emptyFile(url.lastPathComponent)
        }

        var entry = try parseEPUB(
            data: archiveData,
            filename: url.lastPathComponent,
            publishedAt: resourceValues?.contentModificationDate,
            limits: limits
        )
        // Stage only a validated Files original, not an in-memory parser preview.
        entry.stagedOriginal = try LocalDocumentOriginal(archiveData)
        return entry
    }

    /// Parses an in-memory `.epub` archive via `ZIPFoundation` + `EPUBImportSecurityPolicy`
    /// with fail-closed zip-slip, zip-bomb (header + streaming), symlink, and DRM enforcement.
    public static func parseEPUB(
        data archiveData: Data,
        filename: String,
        publishedAt: Date? = nil,
        limits: EPUBSecurityLimits = .default
    ) throws -> ImportedLibraryEntry {
        let baseFilename = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let fallbackTitle = cleanFilenameTitle(baseFilename)

        do {
            try EPUBImportSecurityPolicy.validateArchiveSize(Int64(archiveData.count), limits: limits)

            let archive: Archive
            do {
                archive = try Archive(data: archiveData, accessMode: .read)
            } catch {
                throw EPUBSecurityError.corruptArchive(reason: error.localizedDescription)
            }

            var descriptors: [EPUBArchiveEntryDescriptor] = []
            var entriesByRawPath: [String: Entry] = [:]
            for entry in archive {
                let kind: EPUBArchiveEntryKind
                switch entry.type {
                case .file:
                    kind = .file
                case .directory:
                    kind = .directory
                case .symlink:
                    kind = .symlink
                }
                descriptors.append(
                    EPUBArchiveEntryDescriptor(
                        rawPath: entry.path,
                        kind: kind,
                        compressedSize: entry.compressedSize,
                        uncompressedSize: entry.uncompressedSize,
                        isEncrypted: false
                    )
                )
                if descriptors.count > limits.maxEntryCount {
                    throw EPUBSecurityError.tooManyEntries(count: descriptors.count, maxCount: limits.maxEntryCount)
                }
                if entriesByRawPath[entry.path] == nil {
                    entriesByRawPath[entry.path] = entry
                }
            }

            // Audit ZIP Central Directory GPBF encryption bit 0 & entry count completeness so
            // `ZIPFoundation.Archive.makeIterator()` can never silently truncate on encrypted entries.
            try EPUBImportSecurityPolicy.assertNoZIPEncryptedOrTruncatedEntries(
                in: archiveData,
                enumeratedEntryCount: descriptors.count,
                limits: limits
            )

            let inventory = try EPUBImportSecurityPolicy.validateArchiveInventory(
                archiveBytes: Int64(archiveData.count),
                entries: descriptors,
                limits: limits
            )

            var zipEntriesByLowerPath: [String: Entry] = [:]
            zipEntriesByLowerPath.reserveCapacity(inventory.validatedEntries.count)
            for validated in inventory.validatedEntries {
                if let zipEntry = entriesByRawPath[validated.rawPath] {
                    zipEntriesByLowerPath[validated.normalizedPath.lowercased()] = zipEntry
                }
            }

            var inflationGuard = EPUBStreamingInflationGuard(limits: limits)

            // 1. Fail-closed DRM check on META-INF/encryption.xml (rights.xml, *.lcpl, sinf.xml already rejected above).
            if inventory.hasEncryptionManifest {
                guard let encEntry = zipEntriesByLowerPath["meta-inf/encryption.xml"] else {
                    throw EPUBSecurityError.drmProtected(reason: "META-INF/encryption.xml could not be opened")
                }
                let encData = try extractValidatedEntryData(
                    from: archive,
                    entry: encEntry,
                    normalizedPath: "META-INF/encryption.xml",
                    inflationGuard: &inflationGuard
                )
                try EPUBImportSecurityPolicy.verifyEncryptionXMLHasNoContentDRM(encData)
            }

            // 2. Parse META-INF/container.xml -> OPF package path (fail closed if missing or unsafe).
            guard let containerEntry = zipEntriesByLowerPath["meta-inf/container.xml"] else {
                throw EPUBSecurityError.missingContainerManifest
            }
            let containerData = try extractValidatedEntryData(
                from: archive,
                entry: containerEntry,
                normalizedPath: "META-INF/container.xml",
                inflationGuard: &inflationGuard
            )
            let opfPath = try EPUBImportSecurityPolicy.parseContainerRootfilePath(containerData, limits: limits)

            guard let opfEntry = zipEntriesByLowerPath[opfPath.lowercased()] else {
                throw EPUBSecurityError.invalidOPFPackage(reason: "OPF package missing at \(opfPath)")
            }
            let opfData = try extractValidatedEntryData(
                from: archive,
                entry: opfEntry,
                normalizedPath: opfPath,
                inflationGuard: &inflationGuard
            )
            let package = try EPUBImportSecurityPolicy.parseOPFPackage(opfData, opfPath: opfPath, limits: limits)

            // 3. Parse EPUB 3 Nav TOC (preferred) or EPUB 2 NCX TOC — fail closed on any EPUBSecurityError
            // (never swallow streaming zip-bomb or size-cap violations via try?).
            var tocEntries: [EPUBTOCEntry] = []
            if let navPath = package.tocNavPath,
               let navEntry = zipEntriesByLowerPath[navPath.lowercased()] {
                let navData = try extractValidatedEntryData(
                    from: archive,
                    entry: navEntry,
                    normalizedPath: navPath,
                    inflationGuard: &inflationGuard
                )
                tocEntries = EPUBImportSecurityPolicy.parseEPUB3NavTOC(navData, navPath: navPath, limits: limits)
            }
            if tocEntries.isEmpty,
               let ncxPath = package.tocNCXPath,
               let ncxEntry = zipEntriesByLowerPath[ncxPath.lowercased()] {
                let ncxData = try extractValidatedEntryData(
                    from: archive,
                    entry: ncxEntry,
                    normalizedPath: ncxPath,
                    inflationGuard: &inflationGuard
                )
                tocEntries = EPUBImportSecurityPolicy.parseEPUB2NCXTOC(ncxData, ncxPath: ncxPath, limits: limits)
            }

            let tocByLowerPath = Dictionary(
                tocEntries.map { ($0.normalizedPath.lowercased(), $0.title) },
                uniquingKeysWith: { first, _ in first }
            )

            // 4. Stream spine chapters in memory and convert XHTML/HTML -> canonical markdown_v1.
            var chapterInputs: [EPUBChapterInput] = []
            for spineItem in package.orderedReadableSpineItems.prefix(limits.maxChapters) {
                guard let chapterEntry = zipEntriesByLowerPath[spineItem.normalizedPath.lowercased()] else {
                    continue
                }
                let chapterData = try extractValidatedEntryData(
                    from: archive,
                    entry: chapterEntry,
                    normalizedPath: spineItem.normalizedPath,
                    inflationGuard: &inflationGuard
                )
                let tocTitle = tocByLowerPath[spineItem.normalizedPath.lowercased()]

                // Prefer strict Apple XMLParser for well-formed XHTML; fall back to SwiftSoup HTML5 DOM
                // for legacy non-strict EPUB 2 chapters (zero custom regex HTML stripping).
                if let strictConversion = try? LocalHTMLMarkdownConverter.convertXHTMLToMarkdown(
                    chapterData,
                    fallbackHeadingTitle: tocTitle
                ), !strictConversion.markdown.isEmpty {
                    chapterInputs.append(
                        EPUBChapterInput(
                            spineIndex: spineItem.spineIndex,
                            normalizedPath: spineItem.normalizedPath,
                            tocTitle: tocTitle,
                            xhtmlData: chapterData,
                            markdownOverride: strictConversion.markdown
                        )
                    )
                } else if let htmlString = decodeUTF8OrLatin1(chapterData),
                          let lenientConversion = try? LocalHTMLSwiftSoupAdapter.projectHTMLToMarkdown(
                              htmlString,
                              fallbackHeadingTitle: tocTitle
                          ),
                          !lenientConversion.markdown.isEmpty {
                    chapterInputs.append(
                        EPUBChapterInput(
                            spineIndex: spineItem.spineIndex,
                            normalizedPath: spineItem.normalizedPath,
                            tocTitle: tocTitle,
                            xhtmlData: Data(),
                            markdownOverride: lenientConversion.markdown
                        )
                    )
                }
            }

            let projection = try EPUBImportSecurityPolicy.projectChaptersToCanonicalMarkdown(
                packageTitle: package.title,
                authors: package.authors,
                language: package.language,
                fallbackTitle: fallbackTitle,
                tocEntries: tocEntries,
                chapters: chapterInputs,
                limits: limits
            )

            let slug = makeSlug(from: baseFilename)
            let fingerprint = SHA256.hash(data: archiveData).prefix(8)
                .map { String(format: "%02x", $0) }.joined()
            var entry = ImportedLibraryEntry(
                title: projection.title,
                author: projection.author,
                domain: "local.epub",
                sourceURL: "readerpod://local/epub/\(slug)-\(fingerprint).epub",
                tags: ["epub", "imported"],
                note: "",
                blocks: projection.blocks,
                highlights: [],
                publishedAt: publishedAt ?? Date(),
                canonicalMarkdown: projection.markdownBody,
                epubLocatorBridge: projection.locatorBridge
            )
            entry.fileSourceType = .epub
            return entry
        } catch let securityError as EPUBSecurityError {
            throw mapEPUBSecurityError(securityError, filename: filename)
        }
    }

    private static func extractValidatedEntryData(
        from archive: Archive,
        entry: Entry,
        normalizedPath: String,
        inflationGuard: inout EPUBStreamingInflationGuard
    ) throws -> Data {
        var tracker = inflationGuard.makeEntryTracker(
            path: normalizedPath,
            compressedSize: entry.compressedSize,
            isTextEntry: EPUBImportSecurityPolicy.isTextEntry(path: normalizedPath)
        )
        var output = Data()
        var localGuard = inflationGuard
        do {
            _ = try archive.extract(entry, bufferSize: 65_536, skipCRC32: false) { chunk in
                try localGuard.recordChunk(byteCount: chunk.count, tracker: &tracker)
                output.append(chunk)
            }
        } catch let securityError as EPUBSecurityError {
            inflationGuard = localGuard
            throw securityError
        } catch {
            inflationGuard = localGuard
            throw EPUBSecurityError.corruptArchive(reason: error.localizedDescription)
        }
        inflationGuard = localGuard
        return output
    }

    private static func mapEPUBSecurityError(_ error: EPUBSecurityError, filename: String) -> FileImportError {
        switch error {
        case .drmProtected, .encryptedEntryForbidden:
            return .drmProtectedEPUB(filename)
        case .emptyArchive, .emptySpineOrContent:
            return .emptyFile(filename)
        case .corruptArchive, .missingContainerManifest, .invalidContainerManifest, .invalidOPFPackage:
            return .invalidEPUB(filename)
        case .archiveTooLarge, .tooManyEntries, .symlinkEntryForbidden, .pathTraversalDetected,
             .invalidEntryPath, .duplicateNormalizedPath, .entryTooLarge,
             .totalUncompressedSizeExceeded, .suspiciousCompressionRatio:
            return .unsafeEPUB(filename, reason: error.localizedDescription)
        }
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

    /// Async off-MainActor file importer supporting hybrid `PDFKit` + on-device `Vision` OCR
    /// for scanned PDF pages alongside hardened `ZIPFoundation` EPUB and `SwiftSoup` HTML imports.
    public static func importFileAsync(
        at url: URL,
        pdfOCRConfiguration: PDFOCRConfiguration = .default,
        pdfOCREngine: any PDFPageOCREngine = AppleVisionPDFOCREngine(),
        epubLimits: EPUBSecurityLimits = .default
    ) async throws -> [ImportedLibraryEntry] {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let entry = try await LocalDocumentParser.parsePDFWithVisionOCR(
                at: url,
                configuration: pdfOCRConfiguration,
                ocrEngine: pdfOCREngine
            )
            return [entry]
        }
        if ext == "epub" {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let entry = try LocalDocumentParser.parseEPUB(at: url, limits: epubLimits)
            return [entry]
        }
        return try importFile(at: url)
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

/// A local parser can produce either a web link or a named device document.
/// Identity follows the same web-key rules as saving a link; opaque local
/// names and case-sensitive paths must never collapse by title or domain.
private struct FileImportSource {
    let key: String
    let isWeb: Bool

    init?(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let web = ShareHandoff.webURL(value) {
            key = ShareHandoff.libraryURL(web)
            isWeb = true
        } else {
            guard let url = URL(string: value, encodingInvalidCharacters: false),
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  !url.path.isEmpty, url.path != "/",
                  (url.scheme == "readerpod" && ["local", "local-pdf"].contains(url.host ?? ""))
                    || (url.scheme == "readwise" && url.host == "book") else { return nil }
            key = url.absoluteString
            isWeb = false
        }
    }
}

@MainActor
public extension ReaderPodAppStore {
    /// Commit source rows before exposing them. A failed write or an
    /// ambiguous existing destination is not a duplicate or a saved item.
    @discardableResult
    func importParsedEntries(
        _ entries: [ImportedLibraryEntry]
    ) -> FileImportSummary {
        guard !entries.isEmpty else { return .init(itemsAdded: 0, highlightsAdded: 0) }
        var itemsAdded = 0
        var feedsAdded = 0
        var highlightsAdded = 0
        var itemsAlreadyPresent = 0
        var feedsAlreadyPresent = 0
        var itemsNotSaved = 0
        var itemsWaitingForSync = 0
        var highlightsNotSaved = 0
        var detailsNotSaved = 0

        guard let scope = localLibraryScope, let libraryStore,
              let existing = try? libraryStore.database.scopedLibrary(scope).rows else {
            bannerMessage = "Couldn’t confirm a save in the current library. No import was started."
            return .init(
                itemsAdded: 0, highlightsAdded: 0, itemsNotSaved: entries.count,
                highlightsNotSaved: entries.reduce(0) { $0 + $1.highlights.count }
            )
        }
        var savedBySource: [String: [LocalLibraryRecord]] = [:]
        for row in existing {
            guard let source = FileImportSource(row.canonicalURL) else { continue }
            savedBySource[source.key, default: []].append(row)
        }

        for entry in entries {
            let importBlocks = entry.blocks
            guard localLibraryScope == scope, let source = FileImportSource(entry.sourceURL),
                  !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                itemsNotSaved += 1
                highlightsNotSaved += entry.highlights.count
                continue
            }
            if entry.isFeedSubscription {
                if source.isWeb, subscriptions.contains(where: { FollowActionIdentity.same($0.feedURL, entry.sourceURL) }) {
                    feedsAlreadyPresent += 1
                } else if source.isWeb, subscribeFeed(urlString: entry.sourceURL, title: entry.title) {
                    feedsAdded += 1
                } else {
                    itemsNotSaved += 1
                }
                highlightsNotSaved += entry.highlights.count
                continue
            }

            let candidates = savedBySource[source.key] ?? []
            let target: LibraryItemViewModel
            if !candidates.isEmpty {
                // A local file can share a filename with a different
                // document. Only a verified same-body copy is a duplicate.
                let exact: [LocalLibraryRecord]
                if importBlocks.isEmpty {
                    exact = candidates
                } else if let bodies = try? libraryStore.cachedLibraryBodies(
                    for: candidates, owner: scope.owner, includeMarkdown: false
                ) {
                    exact = candidates.filter { bodies[$0.id]?.blocks == importBlocks }
                } else {
                    exact = []
                }
                guard exact.count == 1, let saved = exact.first else {
                    itemsNotSaved += 1
                    highlightsNotSaved += entry.highlights.count
                    continue
                }
                itemsAlreadyPresent += 1
                if Self.importAwaitsCloud(saved) { itemsWaitingForSync += 1 }
                guard !entry.highlights.isEmpty else { continue }
                guard let current = items.first(where: {
                    $0.id == saved.id && $0.articleID == saved.articleID && $0.readOwnerKey == scope.owner
                }), isVisibleLibraryItem(current) else {
                    highlightsNotSaved += entry.highlights.count
                    continue
                }
                target = current
            } else if source.isWeb && importBlocks.isEmpty {
                // Do not enter saveURL's interactive "re-save" branch: it
                // intentionally moves Queue state and applies incoming notes.
                // A live-only or looser public-story alias is not durable proof.
                guard matchingLibraryItemIndex(forCanonicalURL: source.key, articleID: "") == nil,
                      let saved = saveURL(
                        source.key, tags: entry.tags, note: entry.note, silentDuplicateBanner: true
                      ), !saved.deduplicated else {
                    itemsNotSaved += 1
                    highlightsNotSaved += entry.highlights.count
                    continue
                }
                var confirmed = saved.item
                if let index = items.firstIndex(where: { $0.id == confirmed.id && $0.readOwnerKey == scope.owner }) {
                    var proposed = confirmed
                    proposed.title = entry.title
                    if let author = entry.author, !author.isEmpty, proposed.authors.isEmpty {
                        proposed.authors = [author]
                    }
                    if proposed.title != confirmed.title || proposed.authors != confirmed.authors {
                        if persistImportedItem(proposed, includeContent: false) {
                            items[index] = proposed
                            confirmed = proposed
                        } else {
                            detailsNotSaved += 1
                        }
                    }
                }
                let record = confirmed.toLocalRecord
                savedBySource[source.key] = [record]
                itemsAdded += 1
                if Self.importAwaitsCloud(record) { itemsWaitingForSync += 1 }
                target = confirmed
            } else {
                guard !importBlocks.isEmpty || entry.highlights.contains(where: {
                    !$0.quotedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }) else {
                    itemsNotSaved += 1
                    highlightsNotSaved += entry.highlights.count
                    continue
                }
                let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
                let totalWords = importBlocks.reduce(0) { partial, block in
                    partial + block.plainText.split(whereSeparator: \.isWhitespace).count
                }
                let summaryText = importBlocks.first(where: {
                    $0.blockType == "paragraph" && !$0.plainText.isEmpty
                })?.plainText ?? importBlocks.first(where: { !$0.plainText.isEmpty })?.plainText ?? entry.note
                let created = LibraryItemViewModel(
                    id: UUID().uuidString,
                    articleID: UUID().uuidString,
                    sourceType: entry.fileSourceType ?? .web,
                    canonicalURL: source.key,
                    sourceDomain: entry.domain,
                    title: entry.title,
                    authors: entry.author.map { [$0] } ?? [],
                    summary: summaryText,
                    state: .queue,
                    queueOrder: topOrder,
                    isPinned: false,
                    isFavorite: false,
                    tags: entry.tags,
                    note: entry.note,
                    accessState: entry.fileSourceType == nil ? .publicFull : .authorizedFull,
                    importStatus: "ready",
                    estimatedMinutes: max(1, totalWords / 225),
                    publishedAt: entry.publishedAt,
                    savedAt: Date(),
                    progressLocatorID: nil,
                    progressRatio: 0,
                    readOwnerKey: scope.owner,
                    blocks: importBlocks,
                    transcriptMetadata: nil,
                    transcriptSegments: [],
                    savedVia: .fileImport,
                    bodyCompleteness: importBlocks.isEmpty ? .empty : .full
                )
                guard persistImportedItem(created) else {
                    itemsNotSaved += 1
                    highlightsNotSaved += entry.highlights.count
                    continue
                }
                if let original = entry.stagedOriginal, let owner = scope.owner {
                    do {
                        guard let root = LocalDocumentParser.storedOriginalDirectory() else {
                            throw LocalDocumentOriginal.Failure.invalidLocation
                        }
                        try original.commit(canonicalURL: source.key, owner: owner, root: root)
                    } catch {
                        detailsNotSaved += 1
                    }
                }
                items.insert(created, at: 0)
                savedBySource[source.key] = [created.toLocalRecord]
                itemsAdded += 1
                target = created
            }

            // Parsed external highlights have no verified server-edition
            // anchors. Persist a local copy in this owner scope, with no
            // inferred upload and no edits to earlier notes or colors.
            var additions: [ReaderAnnotation] = []
            for (index, highlight) in entry.highlights.enumerated() {
                let text = highlight.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    highlightsNotSaved += 1
                    continue
                }
                let locator = highlight.blockLocatorID
                    ?? LocatorBuilder.blockLocator(position: index, plainText: highlight.quotedText)
                if annotations.contains(where: {
                    $0.itemID == target.id && $0.articleID == target.articleID &&
                    $0.locatorID == locator && Self.importQuoteKey($0.quotedText) == Self.importQuoteKey(text)
                }) || additions.contains(where: {
                    $0.locatorID == locator && Self.importQuoteKey($0.quotedText) == Self.importQuoteKey(text)
                }) {
                    continue
                }
                let createdAt = highlight.createdAt ?? Date()
                additions.append(ReaderAnnotation(
                    itemID: target.id, articleID: target.articleID, articleTitle: target.title,
                    sourceDomain: target.sourceDomain, locatorID: locator, quotedText: text,
                    isLegacyTrackInferred: true, contentVersion: target.contentVersion,
                    noteBody: highlight.noteBody, createdAt: createdAt, updatedAt: createdAt
                ))
            }
            if !additions.isEmpty {
                if persistImportedAnnotations(additions, scope: scope) {
                    highlightsAdded += additions.count
                } else {
                    highlightsNotSaved += additions.count
                }
            }
        }

        let summary = FileImportSummary(
            itemsAdded: itemsAdded, highlightsAdded: highlightsAdded, feedsAdded: feedsAdded,
            itemsAlreadyPresent: itemsAlreadyPresent, feedsAlreadyPresent: feedsAlreadyPresent,
            itemsNotSaved: itemsNotSaved, itemsWaitingForSync: itemsWaitingForSync,
            highlightsNotSaved: highlightsNotSaved, detailsNotSaved: detailsNotSaved
        )
        var messages: [String] = []
        if summary.totalAdded > 0 {
            messages.append("Saved \(summary.totalAdded) to this device.")
        }
        if itemsWaitingForSync > 0 {
            messages.append("\(itemsWaitingForSync) links awaiting cloud confirmation.")
        }
        if summary.hasUnconfirmed {
            let outstanding = itemsNotSaved + highlightsNotSaved + detailsNotSaved
            messages.append("\(outstanding) entries or details couldn’t be saved.")
        } else if summary.totalAdded == 0 && summary.totalAlreadyPresent == entries.count {
            messages.append("These entries are already in your library.")
        }
        bannerMessage = messages.isEmpty ? nil : messages.joined(separator: " ")
        return summary
    }

    private static func importQuoteKey(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private static func importAwaitsCloud(_ row: LocalLibraryRecord) -> Bool {
        row.readOwnerKey != nil && row.readRevision == nil &&
            [SavedVia.manual.rawValue, SavedVia.shareExtension.rawValue].contains(row.savedVia)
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

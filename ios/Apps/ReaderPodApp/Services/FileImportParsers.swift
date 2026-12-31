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
    public let isArchived: Bool
    public let isStarred: Bool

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
        pdfOCRReport: PDFOCRDocumentReport? = nil,
        isArchived: Bool = false,
        isStarred: Bool = false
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
        self.isArchived = isArchived
        self.isStarred = isStarred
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
    case invalidArchive(String)
    case encryptedArchive(String)
    case unsafeArchive(String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let name):
            return String(localized: "Could not read \"\(name)\". Make sure the file is stored locally and accessible.")
        case .emptyFile(let name):
            return String(localized: "No importable articles, bookmarks, or highlights were found in \"\(name)\".")
        case .unsupportedFileType(let ext):
            return String(localized: "Unsupported file format (\(ext)). Choose a ZIP bundle, Kindle My Clippings.txt, CSV, HTML, OPML, JSON, PDF, EPUB, TXT, or Markdown file.")
        case .invalidPDF(let name):
            return String(localized: "Could not open \"\(name)\" as a PDF document.")
        case .lockedPDF(let name):
            return String(localized: "\"\(name)\" is password-protected and cannot be imported until unlocked.")
        case .invalidEPUB(let name):
            return String(localized: "\"\(name)\" is not a valid EPUB archive.")
        case .drmProtectedEPUB:
            return String(localized: "This EPUB is DRM-protected and cannot be imported. Use a DRM-free EPUB instead.")
        case .unsafeEPUB(_, let reason):
            return reason
        case .invalidArchive(let name):
            return String(localized: "\"\(name)\" is not a valid ZIP archive.")
        case .encryptedArchive(let name):
            return String(localized: "\"\(name)\" is password-protected or encrypted and cannot be imported until unlocked.")
        case .unsafeArchive(_, let reason):
            return reason
        }
    }
}

public struct FileImportSummary: Equatable, Sendable {
    public let itemsAdded: Int
    public let highlightsAdded: Int
    public let feedsAdded: Int
    public let duplicatesSkipped: Int
    public let detectedSource: DetectedImportSource?

    public init(
        itemsAdded: Int,
        highlightsAdded: Int,
        feedsAdded: Int = 0,
        duplicatesSkipped: Int = 0,
        detectedSource: DetectedImportSource? = nil
    ) {
        self.itemsAdded = itemsAdded
        self.highlightsAdded = highlightsAdded
        self.feedsAdded = feedsAdded
        self.duplicatesSkipped = duplicatesSkipped
        self.detectedSource = detectedSource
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

    /// Returns true if the text matches Amazon Kindle's `My Clippings.txt` format (English & Chinese locales).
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
            || normalized.contains("您在位置")
            || normalized.contains("您在第")
            || normalized.contains("的标注")
            || normalized.contains("的笔记")
            || normalized.contains("的书签")
            || normalized.contains("的標註")
            || normalized.contains("的筆記")
            || normalized.contains("添加于")
            || normalized.contains("新增於")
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
                    return String(localized: "Imported \(mergedItems.count) Kindle clippings from \(group.title) by \(author).")
                }
                return String(localized: "Imported \(mergedItems.count) Kindle clippings from \(group.title).")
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
        if lower.contains("note") || cleaned.contains("笔记") || cleaned.contains("筆記") {
            kind = .note
        } else if lower.contains("bookmark") || cleaned.contains("书签") || cleaned.contains("書籤") {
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
            } else if segment.hasPrefix("添加于") {
                let dateText = String(segment.dropFirst("添加于".count)).trimmingCharacters(in: .whitespaces)
                addedDate = parseKindleDate(dateText)
            } else if segment.hasPrefix("新增於") {
                let dateText = String(segment.dropFirst("新增於".count)).trimmingCharacters(in: .whitespaces)
                addedDate = parseKindleDate(dateText)
            } else if segLower.contains("location") {
                if let range = segment.range(of: "location ", options: .caseInsensitive) {
                    let locValue = segment[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    if !locValue.isEmpty {
                        locationParts.append("Location \(locValue)")
                    }
                } else {
                    locationParts.append(segment)
                }
            } else if segment.contains("位置") || segment.contains("页") || segment.contains("頁") {
                if let pageMatch = segment.firstMatch(of: #/第\s*([0-9]+(?:-[0-9]+)?)\s*[页頁]/#) {
                    locationParts.append("第 \(pageMatch.output.1) 页")
                }
                if let locMatch = segment.firstMatch(of: #/位置\s*(#?[0-9]+(?:-[0-9]+)?)/#) {
                    locationParts.append("位置 \(locMatch.output.1)")
                } else if locationParts.isEmpty {
                    locationParts.append(segment)
                }
            } else if segLower.contains("page ") {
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
        let zhHantLocale = Locale(identifier: "zh_TW")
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
                format: "\(year: .defaultDigits)年\(month: .defaultDigits)月\(day: .defaultDigits)日\(weekday: .wide) \(dayPeriod: .standard(.abbreviated))\(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: zhLocale,
                timeZone: .current
            ),
            Date.ParseStrategy(
                format: "\(year: .defaultDigits)年\(month: .defaultDigits)月\(day: .defaultDigits)日\(weekday: .wide) \(dayPeriod: .standard(.abbreviated))\(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: zhHantLocale,
                timeZone: .current
            ),
            Date.ParseStrategy(
                format: "\(year: .defaultDigits)年\(month: .defaultDigits)月\(day: .defaultDigits)日 \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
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
                    return String(localized: "Imported \(count) Readwise highlights from \(title) by \(author).")
                }
                return String(localized: "Imported \(count) Readwise highlights from \(title).")
            }
            return note.isEmpty ? String(localized: "Imported from Readwise.") : note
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
            let categoryAttr = attrs["category"] ?? ""
            let categoryTags = categoryAttr.isEmpty
                ? []
                : categoryAttr
                    .components(separatedBy: CharacterSet(charactersIn: ",;/"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }

            if let rssHubRoute = FeedURLValidator.parseRssHubRoute(xmlURL) {
                pushedFolderStack.append(false)
                let dedupKey = "feed:\(rssHubRoute.canonicalURL.lowercased())"
                guard seenURLs.insert(dedupKey).inserted else { return }

                var tags = ["opml", "feed", "rsshub"]
                for folder in folderStack + categoryTags {
                    let normalizedTag = folder.lowercased()
                    if !normalizedTag.isEmpty && !tags.contains(normalizedTag) {
                        tags.append(normalizedTag)
                    }
                }
                let host = rssHubRoute.siteDomain ?? "rsshub.app"
                let title = rawTitle.isEmpty ? "\(rssHubRoute.namespace)\(rssHubRoute.path)" : rawTitle
                entries.append(
                    ImportedLibraryEntry(
                        title: title,
                        author: nil,
                        domain: host,
                        sourceURL: rssHubRoute.canonicalURL,
                        tags: tags,
                        note: description.isEmpty ? htmlURL : description,
                        blocks: [],
                        highlights: [],
                        publishedAt: nil,
                        isFeedSubscription: true
                    )
                )
            } else if isHTTPURL(xmlURL), let parsedURL = URL(string: xmlURL), let host = parsedURL.host?.lowercased() {
                pushedFolderStack.append(false)
                let dedupKey = "feed:\(xmlURL.lowercased())"
                guard seenURLs.insert(dedupKey).inserted else { return }

                var tags = ["opml", "feed"]
                for folder in folderStack + categoryTags {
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
                for folder in folderStack + categoryTags {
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

            if let rssHubRoute = FeedURLValidator.parseRssHubRoute(xmlURL) {
                guard seenURLs.insert("feed:\(rssHubRoute.canonicalURL.lowercased())").inserted else { continue }
                entries.append(
                    ImportedLibraryEntry(
                        title: rawTitle.isEmpty ? "\(rssHubRoute.namespace)\(rssHubRoute.path)" : rawTitle,
                        author: nil,
                        domain: rssHubRoute.siteDomain ?? "rsshub.app",
                        sourceURL: rssHubRoute.canonicalURL,
                        tags: ["opml", "feed", "rsshub"],
                        note: htmlURL,
                        blocks: [],
                        highlights: [],
                        publishedAt: nil,
                        isFeedSubscription: true
                    )
                )
            } else if isHTTPURL(xmlURL), let parsedURL = URL(string: xmlURL), let host = parsedURL.host?.lowercased() {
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

// MARK: - JSON bookmark and highlight import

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

    /// Extracts selectable text from a local PDF via `PDFKit.PDFDocument` + `PDFTextLayerPolicy`
    /// (`markdown_v1` / `MarkdownBlockProjector`), preserves the original PDF binary for native
    /// `PDFOriginalDocumentView`, and emits a `.pdf`-suffixed canonical URL.
    public static func parsePDF(at url: URL) throws -> ImportedLibraryEntry {
        let rawData = try? Data(contentsOf: url, options: .mappedIfSafe)
        if let rawData {
            return try parsePDF(data: rawData, filename: url.lastPathComponent)
        }
        guard let document = PDFDocument(url: url) else {
            throw FileImportError.invalidPDF(url.lastPathComponent)
        }
        return try parsePDFDocument(document, rawData: nil, filename: url.lastPathComponent)
    }

    /// Parses an in-memory PDF buffer (for example from a ZIP export bundle) via `PDFKit.PDFDocument`.
    public static func parsePDF(data rawData: Data, filename: String) throws -> ImportedLibraryEntry {
        guard !rawData.isEmpty else {
            throw FileImportError.emptyFile(filename)
        }
        guard let document = PDFDocument(data: rawData) else {
            throw FileImportError.invalidPDF(filename)
        }
        return try parsePDFDocument(document, rawData: rawData, filename: filename)
    }

    private static func parsePDFDocument(
        _ document: PDFDocument,
        rawData: Data?,
        filename fullFilename: String
    ) throws -> ImportedLibraryEntry {
        guard !document.isLocked else {
            throw FileImportError.lockedPDF(fullFilename)
        }
        let filename = URL(fileURLWithPath: fullFilename).deletingPathExtension().lastPathComponent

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
            filename: fullFilename,
            pages: pages,
            report: report
        )
        let storedFilename = archiveLocalPDFBinary(rawData, filename: filename)

        return ImportedLibraryEntry(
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

        let storedFilename = archiveLocalPDFBinary(rawData, filename: filename)
        return ImportedLibraryEntry(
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
    }

    private static func archiveLocalPDFBinary(_ rawData: Data?, filename: String) -> String {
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
        return storedFilename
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
                    richSpans: block.richSpans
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
                    richSpans: block.richSpans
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

        return try parseEPUB(
            data: archiveData,
            filename: url.lastPathComponent,
            publishedAt: resourceValues?.contentModificationDate,
            limits: limits
        )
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
            return ImportedLibraryEntry(
                title: projection.title,
                author: projection.author,
                domain: "local.epub",
                sourceURL: "readerpod://local/epub/\(slug).epub",
                tags: ["epub", "imported"],
                note: "",
                blocks: projection.blocks,
                highlights: [],
                publishedAt: publishedAt ?? Date(),
                canonicalMarkdown: projection.markdownBody,
                epubLocatorBridge: projection.locatorBridge
            )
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
        var types: [UTType] = [.zip, .plainText, .commaSeparatedText, .html, .pdf, .epub, .json, .xml]
        if let opmlType = UTType(filenameExtension: "opml"), !types.contains(opmlType) {
            types.append(opmlType)
        }
        if let markdownType = UTType(filenameExtension: "md"), !types.contains(markdownType) {
            types.append(markdownType)
        }
        return types
    }

    /// Async off-MainActor inspection returning detected source platform, structured counts, and parsed entries.
    public static func inspectFileAsync(
        at url: URL,
        pdfOCRConfiguration: PDFOCRConfiguration = .default,
        pdfOCREngine: any PDFPageOCREngine = AppleVisionPDFOCREngine(),
        archiveLimits: EPUBSecurityLimits = .default
    ) async throws -> FileImportInspectionResult {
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
            let source = DetectedImportSource.make(
                format: .pdfDocument,
                fileName: url.lastPathComponent,
                entries: [entry]
            )
            return FileImportInspectionResult(detectedSource: source, entries: [entry])
        }
        if ext == "epub" {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let entry = try LocalDocumentParser.parseEPUB(at: url, limits: archiveLimits)
            let source = DetectedImportSource.make(
                format: .epubBook,
                fileName: url.lastPathComponent,
                entries: [entry]
            )
            return FileImportInspectionResult(detectedSource: source, entries: [entry])
        }
        return try inspectFile(at: url, archiveLimits: archiveLimits)
    }

    /// Stages a private PDF/EPUB into a temporary directory off-MainActor while validating headers/DRM
    /// so the Pre-Import Preview sheet can confirm before invoking `PrivateFileTransfer`.
    public static func stageAndInspectPrivateDocumentAsync(
        at url: URL,
        format: LibraryFileDocument.Format,
        archiveLimits: EPUBSecurityLimits = .default
    ) async throws -> (stagedURL: URL, inspection: FileImportInspectionResult) {
        try Task.checkCancellation()
        let filename = url.lastPathComponent
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FileImportError.unreadableFile(filename)
        }
        guard !rawData.isEmpty else {
            throw FileImportError.emptyFile(filename)
        }

        let entry: ImportedLibraryEntry
        let detectedFormat: ImportSourceFormat
        switch format {
        case .epub:
            entry = try LocalDocumentParser.parseEPUB(data: rawData, filename: filename, limits: archiveLimits)
            detectedFormat = .epubBook
        case .pdf:
            entry = try LocalDocumentParser.parsePDF(data: rawData, filename: filename)
            detectedFormat = .pdfDocument
        }

        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-import-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedURL = stageDir.appendingPathComponent(filename)
        try rawData.write(to: stagedURL, options: .atomic)

        let source = DetectedImportSource.make(
            format: detectedFormat,
            fileName: filename,
            entries: [entry]
        )
        return (stagedURL, FileImportInspectionResult(detectedSource: source, entries: [entry]))
    }

    /// Async off-MainActor file importer supporting all 16+ migration formats, ZIP auto-extraction,
    /// hybrid `PDFKit` + on-device `Vision` OCR, hardened `ZIPFoundation` EPUB, and `SwiftSoup` HTML imports.
    public static func importFileAsync(
        at url: URL,
        pdfOCRConfiguration: PDFOCRConfiguration = .default,
        pdfOCREngine: any PDFPageOCREngine = AppleVisionPDFOCREngine(),
        epubLimits: EPUBSecurityLimits = .default
    ) async throws -> [ImportedLibraryEntry] {
        let inspection = try await inspectFileAsync(
            at: url,
            pdfOCRConfiguration: pdfOCRConfiguration,
            pdfOCREngine: pdfOCREngine,
            archiveLimits: epubLimits
        )
        return inspection.entries
    }

    /// Inspects and parses a user-selected file synchronously with security-scoped resource access.
    public static func inspectFile(
        at url: URL,
        archiveLimits: EPUBSecurityLimits = .default
    ) throws -> FileImportInspectionResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            let entry = try LocalDocumentParser.parsePDF(at: url)
            let source = DetectedImportSource.make(
                format: .pdfDocument,
                fileName: url.lastPathComponent,
                entries: [entry]
            )
            return FileImportInspectionResult(detectedSource: source, entries: [entry])
        }
        if ext == "epub" {
            let entry = try LocalDocumentParser.parseEPUB(at: url, limits: archiveLimits)
            let source = DetectedImportSource.make(
                format: .epubBook,
                fileName: url.lastPathComponent,
                entries: [entry]
            )
            return FileImportInspectionResult(detectedSource: source, entries: [entry])
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FileImportError.unreadableFile(url.lastPathComponent)
        }
        return try inspectData(data, filename: url.lastPathComponent, archiveLimits: archiveLimits)
    }

    /// Inspects and auto-detects any of the 16+ supported migration formats directly from in-memory bytes.
    public static func inspectData(
        _ data: Data,
        filename: String,
        archiveLimits: EPUBSecurityLimits = .default
    ) throws -> FileImportInspectionResult {
        guard !data.isEmpty else {
            throw FileImportError.emptyFile(filename)
        }

        let url = URL(fileURLWithPath: filename)
        let ext = url.pathExtension.lowercased()
        let fallbackTitle = url.deletingPathExtension().lastPathComponent

        // Magic-byte sniff for ZIP/EPUB or PDF when extension is missing or generic
        let isPKZipMagic = data.count >= 4 && data[0] == 0x50 && data[1] == 0x4B
        let isPDFMagic = data.count >= 4 && data[0] == 0x25 && data[1] == 0x50 && data[2] == 0x44 && data[3] == 0x46

        let resolvedFormat: ImportSourceFormat
        let entries: [ImportedLibraryEntry]

        switch ext {
        case "zip":
            return try LibraryMigrationZIPImporter.inspectZIP(
                data: data,
                filename: filename,
                limits: archiveLimits
            )

        case "epub":
            let entry = try LocalDocumentParser.parseEPUB(data: data, filename: filename, limits: archiveLimits)
            resolvedFormat = .epubBook
            entries = [entry]

        case "pdf":
            let entry = try LocalDocumentParser.parsePDF(data: data, filename: filename)
            resolvedFormat = .pdfDocument
            entries = [entry]

        case "csv":
            let text = try decodeTextData(data, filename: filename)
            let parsed = LibraryMigrationCSVParser.detectAndParse(text)
            resolvedFormat = parsed.format
            entries = parsed.entries

        case "opml":
            let text = try decodeTextData(data, filename: filename)
            resolvedFormat = .opml
            entries = OPMLParser.parse(text)

        case "xml":
            let text = try decodeTextData(data, filename: filename)
            if OPMLParser.isOPML(text) {
                resolvedFormat = .opml
                entries = OPMLParser.parse(text)
            } else if BookmarkCSVParser.isHTMLBookmarks(text) {
                let parsed = LibraryMigrationHTMLParser.detectAndParse(text, fallbackTitle: fallbackTitle)
                resolvedFormat = parsed.format
                entries = parsed.entries
            } else {
                resolvedFormat = .opml
                entries = OPMLParser.parse(text)
            }

        case "json":
            let parsed = LibraryMigrationJSONParser.detectAndParse(data)
            resolvedFormat = parsed.format
            entries = parsed.entries

        case "html", "htm":
            let text = try decodeTextData(data, filename: filename)
            let parsed = LibraryMigrationHTMLParser.detectAndParse(text, fallbackTitle: fallbackTitle)
            resolvedFormat = parsed.format
            entries = parsed.entries

        case "md", "markdown":
            let text = try decodeTextData(data, filename: filename)
            let parsed = LibraryMigrationMarkdownParser.detectAndParse(text, fallbackTitle: fallbackTitle)
            resolvedFormat = parsed.format
            entries = parsed.entries

        case "txt", "text", "":
            if isPDFMagic {
                let entry = try LocalDocumentParser.parsePDF(data: data, filename: filename)
                resolvedFormat = .pdfDocument
                entries = [entry]
            } else if isPKZipMagic {
                return try LibraryMigrationZIPImporter.inspectZIP(
                    data: data,
                    filename: filename,
                    limits: archiveLimits
                )
            } else {
                let text = try decodeTextData(data, filename: filename)
                let trimmed = stripBOM(text).trimmingCharacters(in: .whitespacesAndNewlines)
                if OPMLParser.isOPML(trimmed) {
                    resolvedFormat = .opml
                    entries = OPMLParser.parse(trimmed)
                } else if (trimmed.hasPrefix("[") || trimmed.hasPrefix("{")),
                          let jsonResult = Optional(LibraryMigrationJSONParser.detectAndParse(data)),
                          !jsonResult.entries.isEmpty {
                    resolvedFormat = jsonResult.format
                    entries = jsonResult.entries
                } else {
                    let parsed = LibraryMigrationTextParser.detectAndParse(text, fallbackTitle: fallbackTitle)
                    resolvedFormat = parsed.format
                    entries = parsed.entries
                }
            }

        default:
            throw FileImportError.unsupportedFileType(ext)
        }

        let deduplicated = LibraryMigrationCanonicalizer.deduplicateAndMergeEntries(entries)
        guard !deduplicated.isEmpty else {
            throw FileImportError.emptyFile(filename)
        }

        let source = DetectedImportSource.make(
            format: resolvedFormat,
            fileName: filename,
            entries: deduplicated
        )
        return FileImportInspectionResult(detectedSource: source, entries: deduplicated)
    }

    /// Imports a user-selected file from the iOS Files picker with proper security-scoped resource access.
    public static func importFile(at url: URL) throws -> [ImportedLibraryEntry] {
        try inspectFile(at: url).entries
    }

    private static func decodeTextData(_ data: Data, filename: String) throws -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        throw FileImportError.unreadableFile(filename)
    }
}

// MARK: - ReaderPodAppStore File Import Integration

@MainActor
public extension ReaderPodAppStore {
    /// Parses a selected file off-MainActor and computes deduplication preview counts against the live library
    /// without mutating store state.
    func prepareFileImportPreview(at url: URL) async throws -> FileImportPreview {
        if let privateFormat = PrivateFileTransfer.format(for: url) {
            let staged = try await FileImportService.stageAndInspectPrivateDocumentAsync(
                at: url,
                format: privateFormat
            )
            try Task.checkCancellation()
            return buildFileImportPreview(
                from: staged.inspection,
                sourceURL: url,
                stagedPrivateFileURL: staged.stagedURL
            )
        }
        let inspection = try await FileImportService.inspectFileAsync(at: url)
        try Task.checkCancellation()
        return buildFileImportPreview(from: inspection, sourceURL: url)
    }

    /// Computes exact deduplication and new-item counts for an inspected file against current library state.
    func buildFileImportPreview(
        from inspection: FileImportInspectionResult,
        sourceURL: URL,
        stagedPrivateFileURL: URL? = nil
    ) -> FileImportPreview {
        var existingItemKeys = Set<String>()
        var itemKeyByID: [String: String] = [:]
        var itemKeyByArticleID: [String: String] = [:]
        for item in items {
            let key = LibraryMigrationCanonicalizer.dedupKey(for: item.canonicalURL)
            if !key.isEmpty {
                existingItemKeys.insert(key)
                itemKeyByID[item.id] = key
                if !item.articleID.isEmpty {
                    itemKeyByArticleID[item.articleID] = key
                }
            }
        }

        let existingFeedKeys = Set(subscriptions.map { LibraryMigrationCanonicalizer.dedupKey(for: $0.feedURL) })

        var existingQuotesByItemKey: [String: Set<String>] = [:]
        for annotation in annotations {
            let itemKey = itemKeyByID[annotation.itemID] ?? itemKeyByArticleID[annotation.articleID]
            guard let itemKey else { continue }
            let normalizedQuote = annotation.quotedText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !normalizedQuote.isEmpty {
                existingQuotesByItemKey[itemKey, default: []].insert(normalizedQuote)
            }
        }

        var duplicateCount = 0
        var newArticlesCount = 0
        var newFeedsCount = 0
        var newHighlightsCount = 0

        for entry in inspection.entries {
            let key = LibraryMigrationCanonicalizer.dedupKey(for: entry.sourceURL)
            if entry.isFeedSubscription {
                if existingFeedKeys.contains(key) {
                    duplicateCount += 1
                } else {
                    newFeedsCount += 1
                }
            } else {
                if existingItemKeys.contains(key) {
                    duplicateCount += 1
                    let existingQuotes = existingQuotesByItemKey[key] ?? []
                    for highlight in entry.highlights {
                        let norm = highlight.quotedText
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased()
                        if !norm.isEmpty && !existingQuotes.contains(norm) {
                            newHighlightsCount += 1
                        }
                    }
                } else {
                    newArticlesCount += 1
                    newHighlightsCount += entry.highlights.count
                }
            }
        }

        let updatedSource = inspection.detectedSource.withDuplicateCount(duplicateCount)
        return FileImportPreview(
            sourceURL: sourceURL,
            stagedPrivateFileURL: stagedPrivateFileURL,
            detectedSource: updatedSource,
            entries: inspection.entries,
            newArticlesCount: newArticlesCount,
            newHighlightsCount: newHighlightsCount,
            newFeedsCount: newFeedsCount
        )
    }

    /// Commits a previously previewed import into the library store and cleans up any staged temporary files.
    @discardableResult
    func commitImportPreview(_ preview: FileImportPreview) async throws -> FileImportSummary {
        defer { preview.cleanupStagedFile() }
        if let stagedURL = preview.stagedPrivateFileURL {
            let rawSummary = try await importSelectedFile(at: stagedURL)
            return FileImportSummary(
                itemsAdded: rawSummary.itemsAdded,
                highlightsAdded: rawSummary.highlightsAdded,
                feedsAdded: rawSummary.feedsAdded,
                duplicatesSkipped: rawSummary.itemsAdded == 0 ? 1 : 0,
                detectedSource: preview.detectedSource
            )
        }
        return importParsedEntries(preview.entries, detectedSource: preview.detectedSource)
    }

    /// Inserts parsed file import entries (16+ formats, ZIP bundles, Kindle Clippings, OPML, PDF/EPUB/TXT/MD)
    /// into the Queue or Archive while preserving tags, starred state, notes, highlights, and skipping duplicates cleanly.
    @discardableResult
    func importParsedEntries(
        _ entries: [ImportedLibraryEntry],
        detectedSource: DetectedImportSource? = nil
    ) -> FileImportSummary {
        var itemsAdded = 0
        var feedsAdded = 0
        var highlightsAdded = 0
        var duplicatesSkipped = 0

        for entry in entries {
            let entryKey = LibraryMigrationCanonicalizer.dedupKey(for: entry.sourceURL)

            if entry.isFeedSubscription {
                let alreadySubscribed = subscriptions.contains(where: {
                    LibraryMigrationCanonicalizer.dedupKey(for: $0.feedURL) == entryKey
                })
                if alreadySubscribed {
                    duplicatesSkipped += 1
                } else if subscribeFeed(urlString: entry.sourceURL, title: entry.title) {
                    feedsAdded += 1
                }
                continue
            }

            // Skip already-existing library items without clobbering their archive/queue state,
            // while still merging any new tags, missing note, starred state, and new highlights.
            if let existingIdx = items.firstIndex(where: {
                LibraryMigrationCanonicalizer.dedupKey(for: $0.canonicalURL) == entryKey
            }) {
                duplicatesSkipped += 1
                var didMutate = false
                for tag in entry.tags where !items[existingIdx].tags.contains(tag) {
                    items[existingIdx].tags.append(tag)
                    didMutate = true
                }
                if items[existingIdx].note.isEmpty && !entry.note.isEmpty {
                    items[existingIdx].note = entry.note
                    didMutate = true
                }
                if entry.isStarred && !items[existingIdx].isFavorite {
                    items[existingIdx].isFavorite = true
                    didMutate = true
                }
                if didMutate {
                    persistImportedItem(items[existingIdx], includeContent: false)
                }
                let targetItem = items[existingIdx]
                highlightsAdded += attachImportedHighlights(entry.highlights, to: targetItem)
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
                    if result.deduplicated {
                        duplicatesSkipped += 1
                    } else {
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
                            if entry.isArchived && items[idx].state != .archive {
                                items[idx].state = .archive
                                didMutate = true
                            }
                            if entry.isStarred && !items[idx].isFavorite {
                                items[idx].isFavorite = true
                                didMutate = true
                            }
                            if let publishedAt = entry.publishedAt, items[idx].publishedAt == nil {
                                items[idx].publishedAt = publishedAt
                                didMutate = true
                            }
                            if didMutate {
                                targetItem = items[idx]
                                persistImportedItem(targetItem, includeContent: false)
                            }
                        }
                    }
                    highlightsAdded += attachImportedHighlights(entry.highlights, to: targetItem)
                }
                continue
            }

            // Local document, Kindle/Readwise highlights, or Omnivore ZIP full article with content blocks.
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
                state: entry.isArchived ? .archive : .queue,
                queueOrder: topOrder,
                isPinned: false,
                isFavorite: entry.isStarred,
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
            markProvisionalLocalItem(created.id)
            persistImportedItem(created, includeContent: true)
            itemsAdded += 1
            highlightsAdded += attachImportedHighlights(entry.highlights, to: created)
        }

        if feedsAdded > 0 && itemsAdded == 0 && highlightsAdded == 0 {
            bannerMessage = String(localized: "Subscribed to \(feedsAdded) feeds.")
        } else if itemsAdded > 0 || highlightsAdded > 0 || feedsAdded > 0 {
            var parts: [String] = []
            if itemsAdded > 0 {
                parts.append(String(localized: "\(itemsAdded) items"))
            }
            if highlightsAdded > 0 {
                parts.append(String(localized: "\(highlightsAdded) highlights"))
            }
            if feedsAdded > 0 {
                parts.append(String(localized: "\(feedsAdded) feeds"))
            }
            let formattedParts = parts.formatted(.list(type: .and))
            bannerMessage = String(localized: "Imported \(formattedParts) into your library.")
        } else if !entries.isEmpty {
            bannerMessage = String(localized: "All \(entries.count) items are already in your library.")
        }
        return FileImportSummary(
            itemsAdded: itemsAdded,
            highlightsAdded: highlightsAdded,
            feedsAdded: feedsAdded,
            duplicatesSkipped: duplicatesSkipped,
            detectedSource: detectedSource
        )
    }

    private func attachImportedHighlights(
        _ highlights: [ImportedHighlight],
        to targetItem: LibraryItemViewModel
    ) -> Int {
        var added = 0
        for (hIdx, highlight) in highlights.enumerated() {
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
                added += 1
            }
        }
        return added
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
    return cleaned.isEmpty ? String(localized: "Imported Document") : cleaned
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

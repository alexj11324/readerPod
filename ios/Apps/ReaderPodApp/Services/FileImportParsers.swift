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
        publishedAt: Date? = nil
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
    }
}

public enum FileImportError: LocalizedError, Sendable {
    case unreadableFile(String)
    case emptyFile(String)
    case unsupportedFileType(String)
    case invalidPDF(String)
    case lockedPDF(String)
    case invalidEPUB(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let name):
            return "Could not read \"\(name)\". Make sure the file is stored locally and accessible."
        case .emptyFile(let name):
            return "No importable articles, bookmarks, or highlights were found in \"\(name)\"."
        case .unsupportedFileType(let ext):
            return "Unsupported file format (\(ext)). Choose a Kindle My Clippings.txt, CSV, HTML bookmarks, PDF, EPUB, TXT, or Markdown file."
        case .invalidPDF(let name):
            return "Could not open \"\(name)\" as a PDF document."
        case .lockedPDF(let name):
            return "\"\(name)\" is password-protected and cannot be imported until unlocked."
        case .invalidEPUB(let name):
            return "\"\(name)\" is not a valid EPUB archive."
        }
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
    /// Parses RFC-4180 CSV exports from Pocket, Instapaper, Raindrop, Readwise, or generic CSVs.
    public static func parseCSV(_ text: String) -> [ImportedLibraryEntry] {
        let normalized = normalizeNewlines(stripBOM(text))
        let rows = parseRFC4180Rows(normalized)
        guard !rows.isEmpty else { return [] }

        let firstRow = rows[0]
        let hasHeader = !firstRow.contains(where: { isHTTPURL($0) })

        var urlCol: Int?
        var titleCol: Int?
        var tagsCol: Int?
        var selectionCol: Int?
        var noteCol: Int?
        var dateCol: Int?

        let dataStartIndex: Int
        if hasHeader {
            dataStartIndex = 1
            for (index, rawHeader) in firstRow.enumerated() {
                let header = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if urlCol == nil, ["url", "given_url", "resolved_url", "link", "href", "uri", "address"].contains(header) {
                    urlCol = index
                } else if titleCol == nil, ["title", "name", "given_title", "resolved_title", "article_title"].contains(header) {
                    titleCol = index
                } else if tagsCol == nil, ["tags", "tag", "folder", "folders", "labels", "categories", "collection"].contains(header) {
                    tagsCol = index
                } else if selectionCol == nil, ["selection", "highlight", "quote", "excerpt"].contains(header) {
                    selectionCol = index
                } else if noteCol == nil, ["note", "notes", "description", "summary", "comment"].contains(header) {
                    noteCol = index
                } else if dateCol == nil, ["time_added", "timestamp", "created", "created_at", "saved_at", "date"].contains(header) {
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

        guard let resolvedURLCol = urlCol else { return [] }

        var seenURLs = Set<String>()
        var entries: [ImportedLibraryEntry] = []

        for row in rows.dropFirst(dataStartIndex) {
            guard resolvedURLCol < row.count else { continue }
            let rawURL = row[resolvedURLCol].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isHTTPURL(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() else {
                continue
            }

            let dedupKey = rawURL.lowercased()
            guard !seenURLs.contains(dedupKey) else { continue }
            seenURLs.insert(dedupKey)

            let rawTitle = titleCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? fallbackTitle(from: parsedURL) : rawTitle

            let rawTags = tagsCol.flatMap { $0 < row.count ? row[$0] : nil } ?? ""
            let tags = parseTagList(rawTags)

            let selection = selectionCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let note = noteCol.flatMap { $0 < row.count ? row[$0] : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let publishedAt = dateCol.flatMap { $0 < row.count ? parseFlexibleDate(row[$0]) : nil }

            var highlights: [ImportedHighlight] = []
            if !selection.isEmpty {
                highlights.append(
                    ImportedHighlight(
                        quotedText: selection,
                        noteBody: note,
                        createdAt: publishedAt
                    )
                )
            }

            entries.append(
                ImportedLibraryEntry(
                    title: title,
                    author: nil,
                    domain: host,
                    sourceURL: rawURL,
                    tags: tags,
                    note: note,
                    blocks: [],
                    highlights: highlights,
                    publishedAt: publishedAt
                )
            )
        }

        return entries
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

    private static func parseFlexibleDate(_ raw: String) -> Date? {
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
        return nil
    }

    private static func fallbackTitle(from url: URL) -> String {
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

// MARK: - Local Document Parser (PDF, TXT, Markdown, HTML, EPUB)

public enum LocalDocumentParser {
    /// Extracts page-by-page text from a real PDF using `PDFKit.PDFDocument`.
    public static func parsePDF(at url: URL) throws -> ImportedLibraryEntry {
        let filename = url.deletingPathExtension().lastPathComponent
        guard let document = PDFDocument(url: url) else {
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

        let title = (metaTitle?.isEmpty == false ? metaTitle! : cleanFilenameTitle(filename))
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

        return ImportedLibraryEntry(
            title: title,
            author: author,
            domain: "local.pdf",
            sourceURL: "readerpod://local/pdf/\(makeSlug(from: url.lastPathComponent))",
            tags: ["pdf", "imported"],
            note: "Imported local PDF (\(pageCount) page\(pageCount == 1 ? "" : "s")).",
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

    /// Registers a local `.epub` file with real file metadata and a clean readable notice.
    public static func parseEPUB(at url: URL) throws -> ImportedLibraryEntry {
        let resourceValues = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let byteCount = resourceValues?.fileSize ?? (try? Data(contentsOf: url, options: .mappedIfSafe).count) ?? 0
        guard byteCount > 0 else {
            throw FileImportError.emptyFile(url.lastPathComponent)
        }

        let title = cleanFilenameTitle(url.deletingPathExtension().lastPathComponent)
        let formattedSize = Int64(byteCount).formatted(.byteCount(style: .file))

        // Inspect header to confirm valid EPUB ZIP container.
        let isValidZip: Bool = {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            let headerData = try? handle.read(upToCount: 4)
            return headerData == Data([0x50, 0x4B, 0x03, 0x04])
        }()
        guard isValidZip else {
            throw FileImportError.invalidEPUB(url.lastPathComponent)
        }
        let formatNote = "Verified EPUB archive (\(formattedSize))."

        let summaryText = "\(formatNote) \"\(title)\" has been added to your Queue. Full multi-chapter EPUB reflow rendering is part of ReaderPod's upcoming EPUB reader milestone."

        let blocks: [ContentBlock] = [
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 0, plainText: title),
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: title
            ),
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 1, plainText: summaryText),
                position: 1,
                blockType: "paragraph",
                plainText: summaryText
            ),
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 2, plainText: "Source file: \(url.lastPathComponent) · Size: \(formattedSize)"),
                position: 2,
                blockType: "paragraph",
                plainText: "Source file: \(url.lastPathComponent) · Size: \(formattedSize)"
            )
        ]

        return ImportedLibraryEntry(
            title: title,
            author: nil,
            domain: "local.epub",
            sourceURL: "readerpod://local/epub/\(makeSlug(from: url.lastPathComponent))",
            tags: ["epub", "imported"],
            note: formatNote,
            blocks: blocks,
            highlights: [],
            publishedAt: resourceValues?.contentModificationDate ?? Date()
        )
    }
}

// MARK: - Unified File Import Service

public enum FileImportService {
    public static var supportedContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .commaSeparatedText, .html, .pdf, .epub]
        if let markdownType = UTType(filenameExtension: "md") {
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
    func importParsedEntries(_ entries: [ImportedLibraryEntry]) -> (itemsAdded: Int, highlightsAdded: Int) {
        var itemsAdded = 0
        var highlightsAdded = 0

        for entry in entries {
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
                        if !entry.title.isEmpty,
                           let idx = items.firstIndex(where: { $0.id == targetItem.id }) {
                            items[idx].title = entry.title
                            targetItem = items[idx]
                            persistImportedItem(targetItem, includeContent: false)
                        }
                    }

                    for (hIdx, highlight) in entry.highlights.enumerated() {
                        let locator = highlight.blockLocatorID
                            ?? LocatorBuilder.blockLocator(position: hIdx, plainText: highlight.quotedText)
                        upsertAnnotation(
                            item: targetItem,
                            locatorID: locator,
                            quotedText: highlight.quotedText,
                            noteBody: highlight.noteBody,
                            color: .yellow,
                            viewLanguage: "en"
                        )
                        highlightsAdded += 1
                    }
                }
                continue
            }

            // Local document or Kindle Clippings with extracted content blocks.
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
                upsertAnnotation(
                    item: targetItem,
                    locatorID: locator,
                    quotedText: highlight.quotedText,
                    noteBody: highlight.noteBody,
                    color: .yellow,
                    viewLanguage: "en"
                )
                highlightsAdded += 1
            }
        }

        if itemsAdded > 0 && highlightsAdded > 0 {
            bannerMessage = "Imported \(itemsAdded) item\(itemsAdded == 1 ? "" : "s") and \(highlightsAdded) highlight\(highlightsAdded == 1 ? "" : "s") into your Queue."
        } else if itemsAdded > 0 {
            bannerMessage = "Imported \(itemsAdded) item\(itemsAdded == 1 ? "" : "s") into your Queue."
        } else if highlightsAdded > 0 {
            bannerMessage = "Imported \(highlightsAdded) highlight\(highlightsAdded == 1 ? "" : "s") into your Queue."
        } else if !entries.isEmpty {
            bannerMessage = "All \(entries.count) item\(entries.count == 1 ? "" : "s") \(entries.count == 1 ? "is" : "are") already in your library."
        }
        return (itemsAdded, highlightsAdded)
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

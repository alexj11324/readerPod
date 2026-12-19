import Foundation
import ReaderPodCore
import SwiftSoup
import ZIPFoundation

// MARK: - Canonical URL & Tag Utilities

public enum LibraryMigrationCanonicalizer {
    private static let trackingQueryKeys: Set<String> = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "ref", "fbclid", "gclid"
    ]

    /// Produces a deterministic deduplication key matching `ReaderPodAppStore.canonicalizeURLString`.
    public static func dedupKey(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let host = url.host?.lowercased(),
           !host.isEmpty,
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = scheme
            components.host = host
            while components.path.count > 1 && components.path.hasSuffix("/") {
                components.path.removeLast()
            }
            if components.path == "/" {
                components.path = ""
            }
            if let queryItems = components.queryItems {
                let filtered = queryItems.filter { !trackingQueryKeys.contains($0.name.lowercased()) }
                components.queryItems = filtered.isEmpty ? nil : filtered
            }
            components.fragment = nil
            return (components.string ?? trimmed).lowercased()
        }
        return trimmed.lowercased()
    }

    /// Parses comma/semicolon/pipe/JSON-array/Python-list/space-delimited tag strings into clean lowercase tags.
    public static func parseFlexibleTagList(_ raw: String, allowSpaceSeparated: Bool = false) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Handle JSON arrays such as `["swift", "ios"]` or `[]`
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            if let data = trimmed.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String] {
                return normalizeTags(parsed)
            }
            // Handle Python-style single-quoted list `['ai', 'reading']` exported by Readwise Reader
            let inner = String(trimmed.dropFirst().dropLast())
            let pieces = inner.components(separatedBy: CharacterSet(charactersIn: ",;|"))
            return normalizeTags(pieces)
        }

        var separatorChars = ",;|"
        if allowSpaceSeparated {
            separatorChars += " \t\n"
        }
        let pieces = trimmed.components(separatedBy: CharacterSet(charactersIn: separatorChars))
        return normalizeTags(pieces)
    }

    /// Splits hierarchical folder/collection paths (e.g. `"Reading/Tech/Swift"`) into clean lowercase tags.
    public static func parseFolderTags(_ raw: String, ignoredRoots: Set<String> = []) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let pieces = trimmed.components(separatedBy: CharacterSet(charactersIn: "/\\>"))
        return normalizeTags(pieces).filter { !ignoredRoots.contains($0) }
    }

    public static func normalizeTags(_ rawTags: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let stripSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'[]{}"))
        for raw in rawTags {
            var clean = raw.trimmingCharacters(in: stripSet)
            while clean.hasPrefix("#") {
                clean = String(clean.dropFirst())
            }
            clean = clean.trimmingCharacters(in: stripSet).lowercased()
            if !clean.isEmpty, seen.insert(clean).inserted {
                result.append(clean)
            }
        }
        return result
    }

    public static func parseBoolFlag(_ value: Any?) -> Bool {
        if let boolVal = value as? Bool {
            return boolVal
        }
        if let intVal = value as? Int {
            return intVal != 0
        }
        if let doubleVal = value as? Double {
            return doubleVal != 0
        }
        if let strVal = value as? String {
            let lower = strVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ["true", "1", "yes", "y", "archived", "archive", "read", "starred", "favorite", "归档", "已归档", "星标"].contains(lower)
        }
        return false
    }

    /// Deduplicates and merges parsed entries across multi-part or ZIP exports without losing tags, highlights, or state.
    public static func deduplicateAndMergeEntries(_ entries: [ImportedLibraryEntry]) -> [ImportedLibraryEntry] {
        var orderedKeys: [String] = []
        var byKey: [String: ImportedLibraryEntry] = [:]

        for entry in entries {
            let prefix = entry.isFeedSubscription ? "feed:" : "item:"
            let key = prefix + dedupKey(for: entry.sourceURL)
            guard !key.isEmpty else { continue }

            guard let existing = byKey[key] else {
                orderedKeys.append(key)
                byKey[key] = entry
                continue
            }

            let mergedTitle = existing.title.isEmpty ? entry.title : existing.title
            let mergedAuthor = (existing.author?.isEmpty == false) ? existing.author : entry.author
            let mergedTags = normalizeTags(existing.tags + entry.tags)
            let mergedNote = existing.note.isEmpty ? entry.note : existing.note
            let mergedBlocks = existing.blocks.count >= entry.blocks.count ? existing.blocks : entry.blocks
            let mergedMarkdown = (existing.canonicalMarkdown?.isEmpty == false) ? existing.canonicalMarkdown : entry.canonicalMarkdown
            let mergedDate: Date? = {
                switch (existing.publishedAt, entry.publishedAt) {
                case (let a?, let b?):
                    return max(a, b)
                case (let a?, nil):
                    return a
                case (nil, let b?):
                    return b
                case (nil, nil):
                    return nil
                }
            }()

            var mergedHighlights = existing.highlights
            var seenQuotes = Set(existing.highlights.map { $0.quotedText.lowercased() })
            for highlight in entry.highlights {
                let norm = highlight.quotedText.lowercased()
                if seenQuotes.insert(norm).inserted {
                    mergedHighlights.append(highlight)
                } else if !highlight.noteBody.isEmpty,
                          let idx = mergedHighlights.firstIndex(where: { $0.quotedText.lowercased() == norm }),
                          mergedHighlights[idx].noteBody.isEmpty {
                    let prev = mergedHighlights[idx]
                    mergedHighlights[idx] = ImportedHighlight(
                        quotedText: prev.quotedText,
                        noteBody: highlight.noteBody,
                        location: prev.location ?? highlight.location,
                        createdAt: prev.createdAt ?? highlight.createdAt,
                        blockLocatorID: prev.blockLocatorID ?? highlight.blockLocatorID
                    )
                }
            }

            byKey[key] = ImportedLibraryEntry(
                id: existing.id,
                title: mergedTitle,
                author: mergedAuthor,
                domain: existing.domain,
                sourceURL: existing.sourceURL,
                tags: mergedTags,
                note: mergedNote,
                blocks: mergedBlocks,
                highlights: mergedHighlights,
                publishedAt: mergedDate,
                isFeedSubscription: existing.isFeedSubscription,
                canonicalMarkdown: mergedMarkdown,
                epubLocatorBridge: existing.epubLocatorBridge ?? entry.epubLocatorBridge,
                pdfOCRReport: existing.pdfOCRReport ?? entry.pdfOCRReport,
                isArchived: existing.isArchived || entry.isArchived,
                isStarred: existing.isStarred || entry.isStarred
            )
        }

        return orderedKeys.compactMap { byKey[$0] }
    }
}

// MARK: - 1. Multi-Format CSV Detector & Parser (Readwise / Pocket / Instapaper / Raindrop / Cubox / Matter / Generic)

public enum LibraryMigrationCSVParser {
    private struct CSVGroup {
        var title: String
        var author: String?
        let domain: String
        let sourceURL: String
        var tags: [String]
        var note: String
        var publishedAt: Date?
        var highlights: [ImportedHighlight]
        var seenQuotes: Set<String>
        var isArchived: Bool
        var isStarred: Bool
    }

    public static func detectFormat(fromHeaders rawHeaders: [String]) -> ImportSourceFormat {
        let headers = Set(rawHeaders.map { normalizeHeader($0) })

        let hasURL = !headers.isDisjoint(with: [
            "url", "given_url", "resolved_url", "source_url", "source url",
            "document_url", "document url", "book_url", "book url",
            "article_url", "article url", "target_url", "link", "href", "链接"
        ])

        // 1. Readwise Highlights CSV
        if headers.contains("highlight")
            && !headers.isDisjoint(with: [
                "book title", "book_title", "book author", "book_author",
                "amazon book id", "amazon_book_id", "highlighted at", "highlighted_at",
                "location type", "location_type"
            ]) {
            return .readwiseHighlights
        }

        // 2. Readwise Reader CSV
        if hasURL && headers.contains("location")
            && !headers.isDisjoint(with: [
                "category", "document tags", "document_tags", "saved date", "saved_date",
                "saved_at", "saved at", "reading progress", "reading_progress",
                "site name", "site_name", "document note", "document_note"
            ]) {
            return .readwiseReader
        }

        // 3. Raindrop.io CSV
        if hasURL && headers.contains("excerpt")
            && !headers.isDisjoint(with: ["id", "folder", "highlights", "cover", "favorite", "created"]) {
            return .raindrop
        }

        // 4. Instapaper CSV
        if hasURL && headers.contains("folder") && headers.contains("timestamp") {
            return .instapaperCSV
        }

        // 5. Pocket CSV
        if hasURL && headers.contains("time_added")
            && (!headers.isDisjoint(with: ["status", "tags"])) {
            return .pocketCSV
        }

        // 6. Cubox CSV (English or Chinese headers)
        if !headers.isDisjoint(with: [
            "cubox_id", "cubox id", "card_type", "card type",
            "group_name", "group name", "target_url", "收藏夹", "链接"
        ]) {
            return .cubox
        }
        if hasURL && headers.contains("folder") && headers.contains("description") && headers.contains("tags")
            && !headers.contains("excerpt") && !headers.contains("timestamp") {
            return .cubox
        }

        // 7. Matter CSV
        if !headers.isDisjoint(with: ["article url", "article_url", "matter_id", "queue_status", "publication"])
            || (hasURL && headers.contains("publisher") && !headers.isDisjoint(with: ["highlights", "highlight", "notes", "tab", "queue"])) {
            return .matter
        }

        return .genericCSV
    }

    public static func detectAndParse(_ text: String) -> (format: ImportSourceFormat, entries: [ImportedLibraryEntry]) {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rows = BookmarkCSVParser.parseRFC4180Rows(normalized)
        guard !rows.isEmpty else { return (.genericCSV, []) }

        let firstRow = rows[0]
        let hasHeader = !firstRow.contains(where: { isHTTPOrHTTPS($0) })
        let detectedFormat = hasHeader ? detectFormat(fromHeaders: firstRow) : .genericCSV

        var urlCol: Int?
        var titleCol: Int?
        var authorCol: Int?
        var tagsCols: [Int] = []
        var folderCol: Int?
        var selectionCol: Int?
        var noteCol: Int?
        var excerptCol: Int?
        var locationCol: Int?
        var statusCol: Int?
        var starredCol: Int?
        var dateCol: Int?

        let dataStartIndex: Int
        if hasHeader {
            dataStartIndex = 1
            for (index, rawHeader) in firstRow.enumerated() {
                let header = normalizeHeader(rawHeader)
                if urlCol == nil, [
                    "url", "given_url", "resolved_url", "source_url", "source url",
                    "document_url", "document url", "book_url", "book url",
                    "article_url", "article url", "target_url", "link", "href", "uri", "address", "链接"
                ].contains(header) {
                    urlCol = index
                } else if titleCol == nil, [
                    "title", "book title", "book_title", "article title", "article_title",
                    "document_title", "document title", "name", "given_title", "resolved_title", "标题"
                ].contains(header) {
                    titleCol = index
                } else if authorCol == nil, [
                    "author", "book author", "book_author", "authors", "creator", "byline", "作者"
                ].contains(header) {
                    authorCol = index
                } else if [
                    "tags", "tag", "document tags", "document_tags", "labels", "categories", "标签"
                ].contains(header) {
                    tagsCols.append(index)
                } else if folderCol == nil, [
                    "folder", "folders", "collection", "group_name", "group name", "收藏夹"
                ].contains(header) {
                    folderCol = index
                } else if selectionCol == nil, [
                    "selection", "highlight", "highlights", "quote", "text", "annotation", "annotations", "标注"
                ].contains(header) {
                    selectionCol = index
                } else if noteCol == nil, [
                    "note", "notes", "document note", "document_note", "comment", "description", "summary", "备注", "描述"
                ].contains(header) {
                    noteCol = index
                } else if excerptCol == nil, ["excerpt"].contains(header) {
                    excerptCol = index
                } else if locationCol == nil, ["location", "page", "position"].contains(header) {
                    locationCol = index
                } else if statusCol == nil, [
                    "status", "state", "archived", "is_archived", "tab", "queue", "queue_status", "状态"
                ].contains(header) {
                    statusCol = index
                } else if starredCol == nil, [
                    "starred", "is_starred", "favorite", "is_favorite", "星标"
                ].contains(header) {
                    starredCol = index
                } else if dateCol == nil, [
                    "time_added", "timestamp", "created", "created_at", "saved_at", "saved at",
                    "saved date", "saved_date", "date", "highlighted at", "highlighted_at", "创建时间"
                ].contains(header) {
                    dateCol = index
                }
            }
        } else {
            dataStartIndex = 0
            urlCol = firstRow.firstIndex(where: { isHTTPOrHTTPS($0) })
            if let uCol = urlCol, firstRow.count > 1 {
                titleCol = uCol == 0 ? 1 : 0
            }
        }

        if urlCol == nil {
            let sampleRows = rows.dropFirst(dataStartIndex).prefix(5)
            outer: for row in sampleRows {
                for (index, cell) in row.enumerated() where isHTTPOrHTTPS(cell) {
                    urlCol = index
                    break outer
                }
            }
        }

        let canParseHighlightOnlyBooks = titleCol != nil && (selectionCol != nil || noteCol != nil)
        guard urlCol != nil || canParseHighlightOnlyBooks else {
            return (detectedFormat, [])
        }

        var orderedKeys: [String] = []
        var grouped: [String: CSVGroup] = [:]

        for row in rows.dropFirst(dataStartIndex) {
            let rawURL = cell(row, urlCol)
            let rawTitle = cell(row, titleCol)
            let rawAuthor = cell(row, authorCol)
            let rawFolder = cell(row, folderCol)
            let rawLocation = cell(row, locationCol)
            let rawStatus = cell(row, statusCol)
            let rawStarred = cell(row, starredCol)
            let selection = cell(row, selectionCol)
            let rawNote = cell(row, noteCol)
            let rawExcerpt = cell(row, excerptCol)
            let publishedAt = dateCol.flatMap { $0 < row.count ? BookmarkCSVParser.parseFlexibleDate(row[$0]) : nil }

            // Collect tags from all tag columns + meaningful folder names
            var rowTags: [String] = []
            for tCol in tagsCols {
                rowTags.append(contentsOf: LibraryMigrationCanonicalizer.parseFlexibleTagList(cell(row, tCol)))
            }

            // Compute archived & starred states per format semantics
            var rowArchived = false
            var rowStarred = LibraryMigrationCanonicalizer.parseBoolFlag(rawStarred)

            if !rawStatus.isEmpty {
                let statusLower = rawStatus.lowercased()
                if ["archive", "archived", "read", "true", "1", "归档", "已归档"].contains(statusLower) {
                    rowArchived = true
                } else if ["starred", "favorite"].contains(statusLower) {
                    rowStarred = true
                }
            }

            // Readwise Reader uses `Location` column for `new` / `later` / `archive` / `feed`
            if detectedFormat == .readwiseReader, !rawLocation.isEmpty {
                let locLower = rawLocation.lowercased()
                if locLower == "archive" || locLower == "archived" {
                    rowArchived = true
                }
            }

            // Folder semantics (Instapaper: Unread/Archive/Starred/Custom; Raindrop: Reading/Tech; Cubox: 归档/Folder)
            if !rawFolder.isEmpty {
                let folderLower = rawFolder.lowercased()
                if ["archive", "archived", "read archive", "归档", "已归档"].contains(folderLower) {
                    rowArchived = true
                } else if ["starred", "favorites", "favorite", "星标"].contains(folderLower) {
                    rowStarred = true
                } else if !["unread", "inbox", "unsorted", "all", "later", "new", "queue", "全部", "收件箱"].contains(folderLower) {
                    rowTags.append(contentsOf: LibraryMigrationCanonicalizer.parseFolderTags(
                        rawFolder,
                        ignoredRoots: ["unsorted", "all", "bookmarks", "unread", "inbox"]
                    ))
                }
            }

            rowTags = LibraryMigrationCanonicalizer.normalizeTags(rowTags)

            // Parse highlights (single highlight cell or multi-highlight JSON/newline Raindrop/Matter cell)
            let rowHighlights = extractCSVHighlights(
                rawSelection: selection,
                format: detectedFormat,
                note: rawNote,
                location: detectedFormat == .readwiseReader ? nil : (rawLocation.isEmpty ? nil : rawLocation),
                date: publishedAt
            )

            // Effective article-level note (when excerpt is present in Raindrop, fall back to excerpt if note empty)
            let effectiveNote: String = {
                if !rowHighlights.isEmpty {
                    // For Readwise Highlights / Instapaper Selection, row note belongs to the highlight unless Raindrop/Matter has both
                    if detectedFormat == .raindrop || detectedFormat == .readwiseReader || detectedFormat == .matter {
                        return rawNote.isEmpty ? rawExcerpt : rawNote
                    }
                    return ""
                }
                return rawNote.isEmpty ? rawExcerpt : rawNote
            }()

            let resolvedGroupKey: String
            let resolvedSourceURL: String
            let resolvedDomain: String
            let resolvedTitle: String

            if isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() {
                resolvedGroupKey = "url:\(LibraryMigrationCanonicalizer.dedupKey(for: rawURL))"
                resolvedSourceURL = rawURL
                resolvedDomain = host
                resolvedTitle = rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle
            } else if !rawTitle.isEmpty && (!rowHighlights.isEmpty || !rawNote.isEmpty) {
                let slugSeed = rawAuthor.isEmpty ? rawTitle : "\(rawTitle) \(rawAuthor)"
                let slug = makeMigrationSlug(from: slugSeed)
                resolvedGroupKey = "readwise:\(slug)"
                resolvedSourceURL = "readwise://book/\(slug)"
                resolvedDomain = "readwise.io"
                resolvedTitle = rawTitle
            } else {
                continue
            }

            if grouped[resolvedGroupKey] == nil {
                orderedKeys.append(resolvedGroupKey)
                grouped[resolvedGroupKey] = CSVGroup(
                    title: resolvedTitle,
                    author: rawAuthor.isEmpty ? nil : rawAuthor,
                    domain: resolvedDomain,
                    sourceURL: resolvedSourceURL,
                    tags: [],
                    note: effectiveNote,
                    publishedAt: publishedAt,
                    highlights: [],
                    seenQuotes: [],
                    isArchived: rowArchived,
                    isStarred: rowStarred
                )
            }

            guard var group = grouped[resolvedGroupKey] else { continue }
            if group.author == nil && !rawAuthor.isEmpty {
                group.author = rawAuthor
            }
            for tag in rowTags where !group.tags.contains(tag) {
                group.tags.append(tag)
            }
            group.isArchived = group.isArchived || rowArchived
            group.isStarred = group.isStarred || rowStarred

            if let publishedAt {
                if let existingDate = group.publishedAt {
                    if publishedAt > existingDate {
                        group.publishedAt = publishedAt
                    }
                } else {
                    group.publishedAt = publishedAt
                }
            }

            for highlight in rowHighlights {
                let norm = highlight.quotedText.lowercased()
                if group.seenQuotes.insert(norm).inserted {
                    group.highlights.append(highlight)
                } else if !highlight.noteBody.isEmpty,
                          let existingIdx = group.highlights.firstIndex(where: { $0.quotedText.lowercased() == norm }),
                          group.highlights[existingIdx].noteBody.isEmpty {
                    let prev = group.highlights[existingIdx]
                    group.highlights[existingIdx] = ImportedHighlight(
                        quotedText: prev.quotedText,
                        noteBody: highlight.noteBody,
                        location: prev.location,
                        createdAt: prev.createdAt,
                        blockLocatorID: prev.blockLocatorID
                    )
                }
            }

            if group.note.isEmpty && !effectiveNote.isEmpty {
                group.note = effectiveNote
            }

            grouped[resolvedGroupKey] = group
        }

        var entries: [ImportedLibraryEntry] = []
        for key in orderedKeys {
            guard let group = grouped[key] else { continue }
            if isHTTPOrHTTPS(group.sourceURL) {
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
                        publishedAt: group.publishedAt,
                        isArchived: group.isArchived,
                        isStarred: group.isStarred
                    )
                )
            } else {
                let base = BookmarkCSVParser.buildHighlightBookEntry(
                    title: group.title,
                    author: group.author,
                    domain: group.domain,
                    sourceURL: group.sourceURL,
                    tags: group.tags,
                    note: group.note,
                    highlights: group.highlights,
                    publishedAt: group.publishedAt
                )
                entries.append(
                    ImportedLibraryEntry(
                        id: base.id,
                        title: base.title,
                        author: base.author,
                        domain: base.domain,
                        sourceURL: base.sourceURL,
                        tags: base.tags,
                        note: base.note,
                        blocks: base.blocks,
                        highlights: base.highlights,
                        publishedAt: base.publishedAt,
                        isFeedSubscription: false,
                        canonicalMarkdown: base.canonicalMarkdown,
                        isArchived: group.isArchived,
                        isStarred: group.isStarred
                    )
                )
            }
        }

        return (detectedFormat, entries)
    }

    private static func extractCSVHighlights(
        rawSelection: String,
        format: ImportSourceFormat,
        note: String,
        location: String?,
        date: Date?
    ) -> [ImportedHighlight] {
        let trimmed = rawSelection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Raindrop / Matter / Readwise Reader may serialize multiple highlights as JSON array
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            if let strArray = parsed as? [String] {
                return strArray
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .map { ImportedHighlight(quotedText: $0, noteBody: "", location: location, createdAt: date) }
            }
            if let dictArray = parsed as? [[String: Any]] {
                return dictArray.compactMap { dict in
                    let lowered = Dictionary(
                        dict.map { ($0.key.lowercased(), $0.value) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let quote = (lowered["quote"] as? String)
                        ?? (lowered["text"] as? String)
                        ?? (lowered["highlight"] as? String)
                        ?? ""
                    let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanQuote.isEmpty else { return nil }
                    let hNote = (lowered["note"] as? String) ?? (lowered["annotation"] as? String) ?? ""
                    return ImportedHighlight(
                        quotedText: cleanQuote,
                        noteBody: hNote.trimmingCharacters(in: .whitespacesAndNewlines),
                        location: location,
                        createdAt: date
                    )
                }
            }
        }

        // Raindrop CSV exports multiple highlights in one cell separated by blank lines or newlines
        if (format == .raindrop || format == .matter) && trimmed.contains("\n") {
            let lines = trimmed
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"•-* ")) }
                .filter { !$0.isEmpty }
            if lines.count >= 2 {
                return lines.map { ImportedHighlight(quotedText: $0, noteBody: "", location: location, createdAt: date) }
            }
        }

        return [
            ImportedHighlight(
                quotedText: trimmed,
                noteBody: (format == .raindrop) ? "" : note,
                location: location,
                createdAt: date
            )
        ]
    }

    private static func normalizeHeader(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func cell(_ row: [String], _ idx: Int?) -> String {
        guard let idx, idx >= 0, idx < row.count else { return "" }
        return row[idx].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 2. Multi-Format HTML Bookmark Detector & Parser (Pocket / Instapaper / Cubox / Raindrop / Browser Bookmarks)

public enum LibraryMigrationHTMLParser {
    private static let ignoredBrowserRootFolders: Set<String> = [
        "bookmarks", "bookmarks bar", "bookmarks menu", "bookmarks toolbar",
        "other bookmarks", "favorites", "favorites bar", "reading list",
        "书签", "书签栏", "书签菜单", "收藏夹", "收藏夹栏", "阅读列表"
    ]

    public static func detectAndParse(
        _ html: String,
        fallbackTitle: String
    ) -> (format: ImportSourceFormat, entries: [ImportedLibraryEntry]) {
        let cleaned = html.replacingOccurrences(of: "\u{FEFF}", with: "")
        let lower = cleaned.lowercased()

        // Detect specific bookmark export platforms first
        let detectedBookmarkFormat = detectBookmarkHTMLFormat(cleaned, lower: lower)
        if let bookmarkFormat = detectedBookmarkFormat {
            let entries = parseStructuredBookmarks(cleaned, format: bookmarkFormat)
            if !entries.isEmpty {
                return (bookmarkFormat, entries)
            }
        }

        if BookmarkCSVParser.isHTMLBookmarks(cleaned) {
            let entries = parseStructuredBookmarks(cleaned, format: .browserBookmarks)
            if !entries.isEmpty {
                return (.browserBookmarks, entries)
            }
        }

        let localDoc = LocalDocumentParser.parseHTML(cleaned, fallbackTitle: fallbackTitle)
        return (.localHTML, [localDoc])
    }

    private static func detectBookmarkHTMLFormat(_ html: String, lower: String) -> ImportSourceFormat? {
        if lower.contains("ril_export")
            || lower.contains("<title>pocket export</title>")
            || lower.contains("time_added=")
            || lower.contains("<h1>read archive</h1>") {
            return .pocketHTML
        }
        if lower.contains("cubox") || lower.contains("data-tags=") || lower.contains("data-cubox") {
            return .cubox
        }
        if lower.contains("raindrop.io")
            || lower.contains("<title>raindrop")
            || lower.contains("data-important=") {
            return .raindrop
        }
        if lower.contains("<title>instapaper")
            || (lower.contains("<h1>unread</h1>") && (
                lower.contains("<h1>archive</h1>")
                || lower.contains("<h1>starred</h1>")
                || lower.contains("<ol>")
                || lower.contains("<ul>")
            )) {
            return .instapaperHTML
        }
        if lower.contains("netscape-bookmark-file") || lower.contains("<dt><a ") {
            return .browserBookmarks
        }
        return nil
    }

    private final class BookmarkDOMWalker {
        let format: ImportSourceFormat
        var entries: [ImportedLibraryEntry] = []
        var entryIndexByKey: [String: Int] = [:]
        var currentH1Section: String = ""
        var folderStack: [String] = []
        var lastEntryIndex: Int?

        init(format: ImportSourceFormat) {
            self.format = format
        }

        func walk(container: Element) {
            var pendingDLFolder: String?
            for child in container.children().array() {
                let tag = child.tagName().lowercased()
                switch tag {
                case "h1":
                    let text = (try? child.text())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    currentH1Section = text
                    pendingDLFolder = nil

                case "h3":
                    let text = (try? child.text())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !text.isEmpty {
                        pendingDLFolder = text
                    }

                case "dl":
                    let pushedFolder = pendingDLFolder
                    pendingDLFolder = nil
                    if let pushedFolder {
                        folderStack.append(pushedFolder)
                    }
                    walk(container: child)
                    if pushedFolder != nil, !folderStack.isEmpty {
                        folderStack.removeLast()
                    }

                case "dt":
                    // Netscape HTML in HTML5 parsers may place <h3> inside <dt> with <dl> either inside <dt> or as <dt>'s next sibling.
                    var innerH3: String?
                    var consumedByInnerDL = false
                    for dtChild in child.children().array() {
                        let dtTag = dtChild.tagName().lowercased()
                        if dtTag == "h3" {
                            let text = (try? dtChild.text())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            if !text.isEmpty {
                                innerH3 = text
                            }
                        } else if dtTag == "dl" {
                            let folder = innerH3 ?? pendingDLFolder
                            innerH3 = nil
                            pendingDLFolder = nil
                            consumedByInnerDL = true
                            if let folder {
                                folderStack.append(folder)
                            }
                            walk(container: dtChild)
                            if folder != nil, !folderStack.isEmpty {
                                folderStack.removeLast()
                            }
                        } else if dtTag == "a" {
                            emitAnchor(dtChild)
                        } else if dtTag == "dd" {
                            attachDDNote(dtChild)
                        } else {
                            walk(container: dtChild)
                        }
                    }
                    if let innerH3, !consumedByInnerDL {
                        pendingDLFolder = innerH3
                    }

                case "a":
                    emitAnchor(child)

                case "dd":
                    attachDDNote(child)

                default:
                    walk(container: child)
                }
            }
        }

        private func emitAnchor(_ anchor: Element) {
            let rawHref = (try? anchor.attr("href"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard isHTTPOrHTTPS(rawHref), let parsedURL = URL(string: rawHref), let host = parsedURL.host?.lowercased() else {
                return
            }

            let rawTitle = (try? anchor.text())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle

            var rawTags: [String] = []
            for attrName in ["tags", "data-tags", "data-labels"] {
                if let val = try? anchor.attr(attrName), !val.isEmpty {
                    rawTags.append(contentsOf: LibraryMigrationCanonicalizer.parseFlexibleTagList(val))
                }
            }
            if let dataFolder = try? anchor.attr("data-folder"), !dataFolder.isEmpty {
                rawTags.append(contentsOf: LibraryMigrationCanonicalizer.parseFolderTags(
                    dataFolder,
                    ignoredRoots: LibraryMigrationHTMLParser.ignoredBrowserRootFolders
                ))
            }

            var isArchived = false
            var isStarred = false

            // Evaluate H1 section headings (Pocket: Unread / Read Archive; Instapaper: Unread / Archive / Starred / Custom)
            let h1Lower = currentH1Section.lowercased()
            if ["read archive", "archive", "archived", "归档", "已归档"].contains(h1Lower) {
                isArchived = true
            } else if ["starred", "favorites", "favorite", "星标"].contains(h1Lower) {
                isStarred = true
            } else if !h1Lower.isEmpty,
                      !["unread", "bookmarks", "pocket export", "instapaper", "reading list", "bookmarks menu", "cubox"].contains(h1Lower) {
                rawTags.append(h1Lower)
            }

            // Evaluate nested <H3>/<DL> folder stack
            for folder in folderStack {
                let fLower = folder.lowercased()
                if ["archive", "archived", "read archive", "归档", "已归档"].contains(fLower) {
                    isArchived = true
                } else if ["starred", "favorites", "星标"].contains(fLower) && format != .browserBookmarks {
                    isStarred = true
                } else if !LibraryMigrationHTMLParser.ignoredBrowserRootFolders.contains(fLower) {
                    rawTags.append(fLower)
                }
            }

            // Evaluate Cubox / Raindrop data-* attributes
            if let dataState = try? anchor.attr("data-state"), !dataState.isEmpty {
                let st = dataState.lowercased()
                if st == "archived" || st == "archive" || st == "read" {
                    isArchived = true
                }
            }
            if let dataArchived = try? anchor.attr("data-archived"), LibraryMigrationCanonicalizer.parseBoolFlag(dataArchived) {
                isArchived = true
            }
            if let dataStarred = try? anchor.attr("data-starred"), LibraryMigrationCanonicalizer.parseBoolFlag(dataStarred) {
                isStarred = true
            }
            if let dataImportant = try? anchor.attr("data-important"), LibraryMigrationCanonicalizer.parseBoolFlag(dataImportant) {
                isStarred = true
            }

            let dateString: String = {
                for attrName in ["time_added", "add_date", "data-created", "last_modified"] {
                    if let val = try? anchor.attr(attrName), !val.isEmpty {
                        return val
                    }
                }
                return ""
            }()
            let publishedAt = dateString.isEmpty ? nil : BookmarkCSVParser.parseFlexibleDate(dateString)
            let dataNote = (try? anchor.attr("data-note"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let tags = LibraryMigrationCanonicalizer.normalizeTags(rawTags)

            let dedupKey = LibraryMigrationCanonicalizer.dedupKey(for: rawHref)
            if let existingIdx = entryIndexByKey[dedupKey] {
                let prev = entries[existingIdx]
                entries[existingIdx] = ImportedLibraryEntry(
                    id: prev.id,
                    title: prev.title,
                    author: prev.author,
                    domain: prev.domain,
                    sourceURL: prev.sourceURL,
                    tags: LibraryMigrationCanonicalizer.normalizeTags(prev.tags + tags),
                    note: prev.note.isEmpty ? dataNote : prev.note,
                    blocks: prev.blocks,
                    highlights: prev.highlights,
                    publishedAt: prev.publishedAt ?? publishedAt,
                    isArchived: prev.isArchived || isArchived,
                    isStarred: prev.isStarred || isStarred
                )
                lastEntryIndex = existingIdx
                return
            }

            let newEntry = ImportedLibraryEntry(
                title: title,
                author: nil,
                domain: host,
                sourceURL: rawHref,
                tags: tags,
                note: dataNote,
                blocks: [],
                highlights: [],
                publishedAt: publishedAt,
                isArchived: isArchived,
                isStarred: isStarred
            )
            let newIdx = entries.count
            entries.append(newEntry)
            entryIndexByKey[dedupKey] = newIdx
            lastEntryIndex = newIdx
        }

        private func attachDDNote(_ dd: Element) {
            guard let idx = lastEntryIndex, idx < entries.count else { return }
            let noteText = (try? dd.text())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !noteText.isEmpty else { return }
            let existing = entries[idx]
            guard existing.note.isEmpty else { return }
            entries[idx] = ImportedLibraryEntry(
                id: existing.id,
                title: existing.title,
                author: existing.author,
                domain: existing.domain,
                sourceURL: existing.sourceURL,
                tags: existing.tags,
                note: noteText,
                blocks: existing.blocks,
                highlights: existing.highlights,
                publishedAt: existing.publishedAt,
                isArchived: existing.isArchived,
                isStarred: existing.isStarred
            )
        }
    }

    private static func parseStructuredBookmarks(_ html: String, format: ImportSourceFormat) -> [ImportedLibraryEntry] {
        guard let document = try? SwiftSoup.parse(html), let body = document.body() else {
            return BookmarkCSVParser.parseHTMLBookmarks(html)
        }
        let walker = BookmarkDOMWalker(format: format)
        walker.walk(container: body)
        return walker.entries
    }
}

// MARK: - 3. Multi-Format JSON Detector & Parser (Omnivore / Wallabag / GoodLinks / Pinboard / Cubox / Readwise / Generic)

public enum LibraryMigrationJSONParser {
    public struct JSONParseResult: Sendable {
        public let format: ImportSourceFormat
        public let entries: [ImportedLibraryEntry]
        /// Maps `ImportedLibraryEntry.id` -> Omnivore `slug` for matching `content/<slug>.html|.md` inside ZIP bundles.
        public let omnivoreSlugsByEntryID: [String: String]
    }

    public static func detectAndParse(_ data: Data) -> JSONParseResult {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return JSONParseResult(format: .genericJSON, entries: [], omnivoreSlugsByEntryID: [:])
        }

        let (format, objects) = detectFormatAndExtractObjects(from: json)
        guard !objects.isEmpty else {
            return JSONParseResult(format: format, entries: [], omnivoreSlugsByEntryID: [:])
        }

        var entries: [ImportedLibraryEntry] = []
        var slugsByEntryID: [String: String] = [:]

        for obj in objects {
            let lowered = Dictionary(
                obj.map { ($0.key.lowercased(), $0.value) },
                uniquingKeysWith: { first, _ in first }
            )

            // Skip deleted items in Omnivore exports
            if format == .omnivore,
               let state = firstString(in: lowered, keys: ["state"])?.uppercased(),
               state == "DELETED" {
                continue
            }

            let parsed: (entry: ImportedLibraryEntry, slug: String?)?
            switch format {
            case .wallabag:
                parsed = parseWallabagObject(lowered)
            case .goodLinks:
                parsed = parseGoodLinksObject(lowered)
            case .pinboard:
                parsed = parsePinboardObject(lowered)
            case .omnivore:
                parsed = parseOmnivoreObject(lowered)
            case .cubox:
                parsed = parseCuboxObject(lowered)
            case .readwiseReader, .readwiseHighlights, .genericJSON:
                parsed = parseGenericJSONObject(lowered, format: format)
            default:
                parsed = parseGenericJSONObject(lowered, format: format)
            }

            if let parsed {
                entries.append(parsed.entry)
                if let slug = parsed.slug, !slug.isEmpty {
                    slugsByEntryID[parsed.entry.id] = slug
                }
            }
        }

        let merged = LibraryMigrationCanonicalizer.deduplicateAndMergeEntries(entries)
        return JSONParseResult(format: format, entries: merged, omnivoreSlugsByEntryID: slugsByEntryID)
    }

    private static func detectFormatAndExtractObjects(from json: Any) -> (ImportSourceFormat, [[String: Any]]) {
        var rootHintFormat: ImportSourceFormat?
        if let rootDict = json as? [String: Any] {
            let rootKeys = Set(rootDict.keys.map { $0.lowercased() })
            if rootKeys.contains("cubox") || rootKeys.contains("cubox_version") {
                rootHintFormat = .cubox
            } else if rootKeys.contains("omnivore") {
                rootHintFormat = .omnivore
            }
        }

        let objects = extractObjects(from: json)
        guard !objects.isEmpty else {
            return (rootHintFormat ?? .genericJSON, [])
        }

        // Inspect sample keys across up to first 10 objects
        var keySample = Set<String>()
        for obj in objects.prefix(10) {
            for k in obj.keys {
                keySample.insert(k.lowercased())
            }
        }

        if keySample.contains("is_archived") || keySample.contains("is_starred") {
            return (.wallabag, objects)
        }
        if keySample.contains("readat")
            || (keySample.contains("addedat") && keySample.contains("starred") && keySample.contains("summary")) {
            return (.goodLinks, objects)
        }
        if keySample.contains("href") && keySample.contains("description")
            && (keySample.contains("toread") || keySample.contains("extended") || (keySample.contains("meta") && keySample.contains("hash"))) {
            return (.pinboard, objects)
        }
        if !keySample.isDisjoint(with: ["cuboxid", "cubox_id", "groupname", "group_name", "cardtype", "card_type", "targeturl", "target_url"])
            || rootHintFormat == .cubox {
            return (.cubox, objects)
        }
        if (keySample.contains("slug") && !keySample.isDisjoint(with: [
            "labels", "savedat", "readingprogress", "originalhtml", "contentfile", "state", "highlights", "annotations"
        ]))
            || rootHintFormat == .omnivore {
            return (.omnivore, objects)
        }
        if keySample.contains("book_title") || keySample.contains("readwise_url") || keySample.contains("highlighted_at") {
            return (.readwiseHighlights, objects)
        }
        if keySample.contains("category") && keySample.contains("location") && !keySample.isDisjoint(with: ["source_url", "url"]) {
            return (.readwiseReader, objects)
        }

        return (.genericJSON, objects)
    }

    private static func extractObjects(from json: Any) -> [[String: Any]] {
        if let arr = json as? [[String: Any]] {
            return arr
        }
        if let dict = json as? [String: Any] {
            let loweredKeys = Set(dict.keys.map { $0.lowercased() })
            let hasEntryIdentity = !loweredKeys.isDisjoint(with: [
                "title", "resolved_title", "given_title", "book_title", "booktitle",
                "url", "source_url", "sourceurl", "canonical_url", "canonicalurl",
                "target_url", "targeturl", "link", "href"
            ])
            let wrapperKeys = [
                "library_items", "items", "articles", "bookmarks", "entries", "data",
                "library", "documents", "highlights", "books", "saved", "results", "list", "cards", "cubox"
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
                    let extracted = extractObjects(from: nestedDict)
                    if !extracted.isEmpty {
                        return extracted
                    }
                }
            }
            return [dict]
        }
        return []
    }

    // Wallabag JSON: `url`, `title`, `tags`, `annotations` (`quote` + `text`), `is_archived`, `is_starred`
    private static func parseWallabagObject(_ dict: [String: Any]) -> (ImportedLibraryEntry, String?)? {
        let rawURL = firstString(in: dict, keys: ["url", "given_url", "origin_url"]) ?? ""
        guard isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() else {
            return nil
        }
        let title = firstString(in: dict, keys: ["title"]) ?? BookmarkCSVParser.fallbackTitle(from: parsedURL)
        let author = extractAuthor(from: dict)
        let tags = extractTags(from: dict, keys: ["tags", "labels"])
        let isArchived = LibraryMigrationCanonicalizer.parseBoolFlag(dict["is_archived"])
        let isStarred = LibraryMigrationCanonicalizer.parseBoolFlag(dict["is_starred"])
        let publishedAt = extractDate(from: dict, keys: ["created_at", "published_at", "updated_at"])

        // Wallabag annotations use `quote` for the highlighted passage and `text` for the user's note!
        var highlights: [ImportedHighlight] = []
        if let rawAnnotations = dict["annotations"] as? [[String: Any]] {
            for rawAnn in rawAnnotations {
                let lowered = Dictionary(
                    rawAnn.map { ($0.key.lowercased(), $0.value) },
                    uniquingKeysWith: { first, _ in first }
                )
                let quote = firstString(in: lowered, keys: ["quote", "quoted_text", "text"]) ?? ""
                guard !quote.isEmpty else { continue }
                let note: String = {
                    if lowered["quote"] != nil {
                        return firstString(in: lowered, keys: ["text", "note", "comment"]) ?? ""
                    }
                    return firstString(in: lowered, keys: ["note", "comment"]) ?? ""
                }()
                let created = extractDate(from: lowered, keys: ["created_at", "updated_at"]) ?? publishedAt
                highlights.append(ImportedHighlight(quotedText: quote, noteBody: note, createdAt: created))
            }
        }

        let entry = ImportedLibraryEntry(
            title: title,
            author: author,
            domain: host,
            sourceURL: rawURL,
            tags: tags,
            note: firstString(in: dict, keys: ["note", "summary"]) ?? "",
            blocks: [],
            highlights: highlights,
            publishedAt: publishedAt,
            isArchived: isArchived,
            isStarred: isStarred
        )
        return (entry, nil)
    }

    // GoodLinks JSON: `url`, `title`, `summary`, `tags`, `starred`, `readAt`, `addedAt`
    private static func parseGoodLinksObject(_ dict: [String: Any]) -> (ImportedLibraryEntry, String?)? {
        let rawURL = firstString(in: dict, keys: ["url"]) ?? ""
        guard isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() else {
            return nil
        }
        let title = firstString(in: dict, keys: ["title"]) ?? BookmarkCSVParser.fallbackTitle(from: parsedURL)
        let summary = firstString(in: dict, keys: ["summary", "note", "description"]) ?? ""
        let author = extractAuthor(from: dict)
        let tags = extractTags(from: dict, keys: ["tags"])
        let isStarred = LibraryMigrationCanonicalizer.parseBoolFlag(dict["starred"])
        let isArchived: Bool = {
            guard let readAt = dict["readat"], !(readAt is NSNull) else { return false }
            if let num = (readAt as? Double) ?? (readAt as? Int).map(Double.init) {
                return num > 0
            }
            if let str = readAt as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && trimmed != "0" && trimmed.lowercased() != "null"
            }
            return false
        }()
        let publishedAt = extractDate(from: dict, keys: ["addedat", "createdat", "publishedat", "date"])

        let entry = ImportedLibraryEntry(
            title: title,
            author: author,
            domain: host,
            sourceURL: rawURL,
            tags: tags,
            note: summary,
            blocks: [],
            highlights: [],
            publishedAt: publishedAt,
            isArchived: isArchived,
            isStarred: isStarred
        )
        return (entry, nil)
    }

    // Pinboard JSON: `href`, `description` (title!), `extended` (note!), `tags` (space-delimited!), `toread` (`yes`/`no`)
    private static func parsePinboardObject(_ dict: [String: Any]) -> (ImportedLibraryEntry, String?)? {
        let rawURL = firstString(in: dict, keys: ["href", "url"]) ?? ""
        guard isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() else {
            return nil
        }
        let title = firstString(in: dict, keys: ["description", "title"]) ?? BookmarkCSVParser.fallbackTitle(from: parsedURL)
        let note = firstString(in: dict, keys: ["extended", "note"]) ?? ""
        var tags: [String] = []
        if let rawTagStr = dict["tags"] as? String {
            tags = LibraryMigrationCanonicalizer.parseFlexibleTagList(rawTagStr, allowSpaceSeparated: true)
        } else {
            tags = extractTags(from: dict, keys: ["tags"])
        }
        let isArchived: Bool = {
            guard let toread = firstString(in: dict, keys: ["toread"])?.lowercased() else { return false }
            return toread == "no" || toread == "false" || toread == "0"
        }()
        let publishedAt = extractDate(from: dict, keys: ["time", "created_at", "date"])

        let entry = ImportedLibraryEntry(
            title: title,
            author: nil,
            domain: host,
            sourceURL: rawURL,
            tags: tags,
            note: note,
            blocks: [],
            highlights: [],
            publishedAt: publishedAt,
            isArchived: isArchived,
            isStarred: false
        )
        return (entry, nil)
    }

    // Omnivore JSON: `slug`, `title`, `author`, `url`, `labels`, `state`, `highlights`, `savedAt`
    private static func parseOmnivoreObject(_ dict: [String: Any]) -> (ImportedLibraryEntry, String?)? {
        let rawURL = firstString(in: dict, keys: ["url", "originalurl", "original_url", "sourceurl", "source_url"]) ?? ""
        let rawTitle = firstString(in: dict, keys: ["title", "name"]) ?? ""
        let slug = firstString(in: dict, keys: ["slug", "contentfile", "content_file"])
        let author = extractAuthor(from: dict)
        let tags = extractTags(from: dict, keys: ["labels", "tags"])
        let note = firstString(in: dict, keys: ["description", "note", "summary"]) ?? ""
        let publishedAt = extractDate(from: dict, keys: ["savedat", "saved_at", "publishedat", "published_at", "createdat", "created_at"])

        let state = firstString(in: dict, keys: ["state"])?.uppercased() ?? ""
        let isArchived = state == "ARCHIVED" || LibraryMigrationCanonicalizer.parseBoolFlag(dict["isarchived"] ?? dict["is_archived"])
        let isStarred = LibraryMigrationCanonicalizer.parseBoolFlag(dict["isstarred"] ?? dict["is_starred"] ?? dict["starred"])
        let highlights = extractHighlightsPreferringQuote(from: dict, defaultDate: publishedAt)

        if isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() {
            let entry = ImportedLibraryEntry(
                title: rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle,
                author: author,
                domain: host,
                sourceURL: rawURL,
                tags: tags,
                note: note,
                blocks: [],
                highlights: highlights,
                publishedAt: publishedAt,
                isArchived: isArchived,
                isStarred: isStarred
            )
            return (entry, slug)
        } else if !rawTitle.isEmpty {
            let fallbackSlug = makeMigrationSlug(from: slug ?? rawTitle)
            let entry = ImportedLibraryEntry(
                title: rawTitle,
                author: author,
                domain: "omnivore.app",
                sourceURL: "omnivore://item/\(fallbackSlug)",
                tags: tags,
                note: note,
                blocks: [],
                highlights: highlights,
                publishedAt: publishedAt,
                isArchived: isArchived,
                isStarred: isStarred
            )
            return (entry, slug)
        }
        return nil
    }

    // Cubox JSON: `target_url`/`url`, `title`, `description`, `tags`, `groupName`/`folder`, `annotations`, `isArchived`, `isStarred`
    private static func parseCuboxObject(_ dict: [String: Any]) -> (ImportedLibraryEntry, String?)? {
        let rawURL = firstString(in: dict, keys: ["url", "target_url", "targeturl", "link"]) ?? ""
        guard isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() else {
            return nil
        }
        let title = firstString(in: dict, keys: ["title", "name"]) ?? BookmarkCSVParser.fallbackTitle(from: parsedURL)
        let author = extractAuthor(from: dict)
        var tags = extractTags(from: dict, keys: ["tags", "labels"])
        if let folder = firstString(in: dict, keys: ["groupname", "group_name", "folder"]) {
            let fLower = folder.lowercased()
            if !["inbox", "all", "收件箱", "全部", "archive", "归档"].contains(fLower) {
                tags.append(contentsOf: LibraryMigrationCanonicalizer.parseFolderTags(folder))
            }
        }
        let folderLower = firstString(in: dict, keys: ["groupname", "group_name", "folder"])?.lowercased() ?? ""
        let isArchived = LibraryMigrationCanonicalizer.parseBoolFlag(dict["isarchived"] ?? dict["is_archived"] ?? dict["archived"])
            || folderLower == "archive" || folderLower == "归档"
        let isStarred = LibraryMigrationCanonicalizer.parseBoolFlag(dict["isstarred"] ?? dict["is_starred"] ?? dict["starred"])
        let note = firstString(in: dict, keys: ["description", "note", "summary", "memo"]) ?? ""
        let publishedAt = extractDate(from: dict, keys: ["createdat", "created_at", "savedat", "saved_at", "updatedat", "date"])
        let highlights = extractHighlightsPreferringQuote(from: dict, defaultDate: publishedAt)

        let entry = ImportedLibraryEntry(
            title: title,
            author: author,
            domain: host,
            sourceURL: rawURL,
            tags: LibraryMigrationCanonicalizer.normalizeTags(tags),
            note: note,
            blocks: [],
            highlights: highlights,
            publishedAt: publishedAt,
            isArchived: isArchived,
            isStarred: isStarred
        )
        return (entry, nil)
    }

    private static func parseGenericJSONObject(_ dict: [String: Any], format: ImportSourceFormat) -> (ImportedLibraryEntry, String?)? {
        let rawURL = firstString(in: dict, keys: [
            "url", "source_url", "sourceurl", "original_url", "originalurl",
            "canonical_url", "canonicalurl", "resolved_url", "given_url", "link", "href"
        ]) ?? ""
        let rawTitle = firstString(in: dict, keys: [
            "title", "resolved_title", "given_title", "book_title", "booktitle", "name"
        ]) ?? ""
        let author = extractAuthor(from: dict)
        let tags = extractTags(from: dict, keys: ["tags", "labels", "folders", "categories"])
        let note = firstString(in: dict, keys: ["note", "notes", "description", "excerpt", "summary"]) ?? ""
        let publishedAt = extractDate(from: dict, keys: [
            "saved_at", "savedat", "created_at", "createdat", "published_at",
            "publishedat", "time_added", "updated_at", "highlighted_at", "date"
        ])
        let highlights = extractHighlightsPreferringQuote(from: dict, defaultDate: publishedAt)
        let locationState = firstString(in: dict, keys: ["location", "state", "status"])?.lowercased() ?? ""
        let isArchived = LibraryMigrationCanonicalizer.parseBoolFlag(dict["is_archived"] ?? dict["isarchived"] ?? dict["archived"])
            || locationState == "archive" || locationState == "archived"
        let isStarred = LibraryMigrationCanonicalizer.parseBoolFlag(
            dict["is_starred"] ?? dict["isstarred"] ?? dict["starred"] ?? dict["favorite"] ?? dict["is_favorite"]
        )

        if isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() {
            let entry = ImportedLibraryEntry(
                title: rawTitle.isEmpty ? BookmarkCSVParser.fallbackTitle(from: parsedURL) : rawTitle,
                author: author,
                domain: host,
                sourceURL: rawURL,
                tags: tags,
                note: highlights.isEmpty ? note : "",
                blocks: [],
                highlights: highlights,
                publishedAt: publishedAt,
                isArchived: isArchived,
                isStarred: isStarred
            )
            return (entry, nil)
        } else if !rawTitle.isEmpty && (!highlights.isEmpty || !note.isEmpty) {
            let slugSeed = (author?.isEmpty == false) ? "\(rawTitle) \(author ?? "")" : rawTitle
            let slug = makeMigrationSlug(from: slugSeed)
            let base = BookmarkCSVParser.buildHighlightBookEntry(
                title: rawTitle,
                author: author,
                domain: format == .readwiseHighlights ? "readwise.io" : "local.json",
                sourceURL: "readwise://book/\(slug)",
                tags: tags,
                note: note,
                highlights: highlights,
                publishedAt: publishedAt
            )
            let entry = ImportedLibraryEntry(
                id: base.id,
                title: base.title,
                author: base.author,
                domain: base.domain,
                sourceURL: base.sourceURL,
                tags: base.tags,
                note: base.note,
                blocks: base.blocks,
                highlights: base.highlights,
                publishedAt: base.publishedAt,
                isArchived: isArchived,
                isStarred: isStarred
            )
            return (entry, nil)
        }
        return nil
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
        for key in ["authors", "published_by"] {
            if let list = dict[key] as? [String] {
                let joined = list
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: ", ")
                if !joined.isEmpty {
                    return joined
                }
            } else if let str = dict[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private static func extractTags(from dict: [String: Any], keys: [String]) -> [String] {
        var collected: [String] = []
        for key in keys {
            guard let raw = dict[key] else { continue }
            if let list = raw as? [String] {
                collected.append(contentsOf: list)
            } else if let str = raw as? String {
                collected.append(contentsOf: LibraryMigrationCanonicalizer.parseFlexibleTagList(str))
            } else if let objects = raw as? [[String: Any]] {
                for obj in objects {
                    let lowered = Dictionary(
                        obj.map { ($0.key.lowercased(), $0.value) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    if let name = firstString(in: lowered, keys: ["name", "label", "title", "slug"]) {
                        collected.append(name)
                    }
                }
            } else if let tagMap = raw as? [String: Any] {
                collected.append(contentsOf: tagMap.keys)
            }
        }
        return LibraryMigrationCanonicalizer.normalizeTags(collected)
    }

    private static func extractDate(from dict: [String: Any], keys: [String]) -> Date? {
        for key in keys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            if let str = raw as? String, let parsed = BookmarkCSVParser.parseFlexibleDate(str) {
                return parsed
            }
            if !(raw is Bool), let seconds = (raw as? Double) ?? (raw as? Int).map(Double.init), seconds > 100_000 {
                let normalized = seconds > 10_000_000_000 ? seconds / 1000.0 : seconds
                return Date(timeIntervalSince1970: normalized)
            }
        }
        return nil
    }

    private static func extractHighlightsPreferringQuote(
        from dict: [String: Any],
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
                        "quote", "quoted_text", "quotedtext", "highlight", "selection", "text", "content"
                    ]) ?? ""
                    guard !quote.isEmpty else { continue }
                    let hNote = firstString(in: lowered, keys: ["annotation", "note", "notebody", "note_body", "comment"]) ?? ""
                    let hLoc: String? = {
                        if let str = firstString(in: lowered, keys: ["location", "position", "page", "patch"]) {
                            return str
                        }
                        if let rawLoc = lowered["location"], !(rawLoc is Bool) {
                            if let intVal = rawLoc as? Int { return String(intVal) }
                            if let dblVal = rawLoc as? Double { return String(Int(dblVal)) }
                        }
                        return nil
                    }()
                    let hDate = extractDate(from: lowered, keys: ["created_at", "createdat", "updated_at", "highlighted_at", "date"]) ?? defaultDate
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
        return highlights
    }
}

// MARK: - 4. Markdown Frontmatter & Matter Export Parser

public enum LibraryMigrationMarkdownParser {
    private struct YAMLFrontmatter {
        var scalars: [String: String] = [:]
        var lists: [String: [String]] = [:]
        let body: String
    }

    public static func detectAndParse(
        _ text: String,
        fallbackTitle: String
    ) -> (format: ImportSourceFormat, entries: [ImportedLibraryEntry]) {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let frontmatter = parseYAMLFrontmatter(normalized)

        // 1. Detect Matter Export Markdown
        if isMatterMarkdown(normalized, frontmatter: frontmatter) {
            if let entry = parseMatterMarkdown(normalized, frontmatter: frontmatter, fallbackTitle: fallbackTitle) {
                return (.matter, [entry])
            }
        }

        // 2. Markdown with YAML Frontmatter (or standard Markdown via canonical swift-markdown AST)
        if !frontmatter.scalars.isEmpty || !frontmatter.lists.isEmpty {
            let entry = parseFrontmatterMarkdown(frontmatter, fallbackTitle: fallbackTitle)
            return (.markdownDocument, [entry])
        }

        let base = LocalDocumentParser.parseMarkdown(normalized, fallbackTitle: fallbackTitle)
        let entryWithMarkdown = ImportedLibraryEntry(
            id: base.id,
            title: base.title,
            author: base.author,
            domain: base.domain,
            sourceURL: base.sourceURL,
            tags: base.tags,
            note: base.note,
            blocks: base.blocks,
            highlights: base.highlights,
            publishedAt: base.publishedAt,
            canonicalMarkdown: normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : normalized
        )
        return (.markdownDocument, [entryWithMarkdown])
    }

    private static func isMatterMarkdown(_ normalized: String, frontmatter: YAMLFrontmatter) -> Bool {
        let lower = normalized.lowercased()
        if let source = frontmatter.scalars["source"]?.lowercased(), source.contains("matter") {
            return true
        }
        if let exporter = frontmatter.scalars["exported_from"]?.lowercased(), exporter.contains("matter") {
            return true
        }
        if lower.contains("getmatter.com") {
            return true
        }
        let hasMetadataSection = lower.contains("## metadata")
        let hasHighlightsSection = lower.contains("## highlights") || lower.contains("### highlights")
        if hasMetadataSection && (hasHighlightsSection || lower.contains("* url:") || lower.contains("- url:")) {
            return true
        }
        if hasHighlightsSection && (frontmatter.scalars["url"] != nil || lower.contains("url: https://") || lower.contains("[view original](")) {
            return true
        }
        return false
    }

    private static func parseMatterMarkdown(
        _ normalized: String,
        frontmatter: YAMLFrontmatter,
        fallbackTitle: String
    ) -> ImportedLibraryEntry? {
        let lines = frontmatter.body.components(separatedBy: "\n")

        var title = frontmatter.scalars["title"] ?? ""
        var author = frontmatter.scalars["author"]
        var sourceURL = frontmatter.scalars["url"] ?? frontmatter.scalars["source_url"] ?? ""
        var tags = frontmatter.lists["tags"] ?? LibraryMigrationCanonicalizer.parseFlexibleTagList(frontmatter.scalars["tags"] ?? "")
        var note = frontmatter.scalars["note"] ?? frontmatter.scalars["summary"] ?? ""
        var publishedAt = (frontmatter.scalars["saved"] ?? frontmatter.scalars["date"] ?? frontmatter.scalars["created"])
            .flatMap { BookmarkCSVParser.parseFlexibleDate($0) }
        var isArchived = LibraryMigrationCanonicalizer.parseBoolFlag(frontmatter.scalars["archived"] ?? frontmatter.scalars["status"])

        enum Section { case header, metadata, highlights, other }
        var currentSection: Section = .header
        var highlights: [ImportedHighlight] = []

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("# ") && title.isEmpty {
                title = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }

            let lowerTrimmed = trimmed.lowercased()
            if lowerTrimmed == "## metadata" || lowerTrimmed == "### metadata" {
                currentSection = .metadata
                continue
            }
            if lowerTrimmed == "## highlights" || lowerTrimmed == "### highlights" {
                currentSection = .highlights
                continue
            }
            if trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") {
                currentSection = .other
                continue
            }

            if currentSection == .metadata || currentSection == .header {
                let bulletBody = stripLeadingBullet(trimmed)
                if let val = valueAfterPrefix(bulletBody, prefixes: ["author:", "by:"]) {
                    if author == nil || author?.isEmpty == true {
                        author = val
                    }
                } else if let val = valueAfterPrefix(bulletBody, prefixes: ["url:", "source:", "link:"]) {
                    if let extractedURL = extractFirstHTTPURL(from: val) {
                        sourceURL = extractedURL
                    }
                } else if let val = valueAfterPrefix(bulletBody, prefixes: ["tags:", "labels:"]) {
                    tags.append(contentsOf: LibraryMigrationCanonicalizer.parseFlexibleTagList(val, allowSpaceSeparated: val.contains("#")))
                } else if let val = valueAfterPrefix(bulletBody, prefixes: ["saved:", "date:", "created:", "published:"]) {
                    publishedAt = publishedAt ?? BookmarkCSVParser.parseFlexibleDate(val)
                } else if let val = valueAfterPrefix(bulletBody, prefixes: ["status:", "state:"]) {
                    if val.lowercased() == "archive" || val.lowercased() == "archived" {
                        isArchived = true
                    }
                } else if let val = valueAfterPrefix(bulletBody, prefixes: ["note:", "notes:"]) {
                    if note.isEmpty { note = val }
                } else if sourceURL.isEmpty, let extractedURL = extractFirstHTTPURL(from: bulletBody) {
                    sourceURL = extractedURL
                }
            } else if currentSection == .highlights {
                let isIndented = rawLine.hasPrefix("  ") || rawLine.hasPrefix("\t")
                let stripped = stripLeadingBullet(trimmed)
                if let noteVal = valueAfterPrefix(stripped, prefixes: ["note:", "**note**:", "**note:**"]) {
                    if !highlights.isEmpty {
                        let last = highlights[highlights.count - 1]
                        let combinedNote = last.noteBody.isEmpty ? noteVal : "\(last.noteBody)\n\(noteVal)"
                        highlights[highlights.count - 1] = ImportedHighlight(
                            quotedText: last.quotedText,
                            noteBody: combinedNote,
                            location: last.location,
                            createdAt: last.createdAt
                        )
                    } else if note.isEmpty {
                        note = noteVal
                    }
                } else if isIndented && !highlights.isEmpty && !stripped.isEmpty {
                    let last = highlights[highlights.count - 1]
                    let combinedNote = last.noteBody.isEmpty ? stripped : "\(last.noteBody)\n\(stripped)"
                    highlights[highlights.count - 1] = ImportedHighlight(
                        quotedText: last.quotedText,
                        noteBody: combinedNote,
                        location: last.location,
                        createdAt: last.createdAt
                    )
                } else {
                    var quoteText = stripped
                    if quoteText.hasPrefix(">") {
                        quoteText = String(quoteText.dropFirst()).trimmingCharacters(in: .whitespaces)
                    }
                    quoteText = quoteText.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”"))
                    if !quoteText.isEmpty {
                        highlights.append(ImportedHighlight(quotedText: quoteText, createdAt: publishedAt))
                    }
                }
            }
        }

        let cleanTitle = title.isEmpty ? cleanMigrationFilenameTitle(fallbackTitle) : title
        var normalizedTags = LibraryMigrationCanonicalizer.normalizeTags(tags)
        if !normalizedTags.contains("matter") {
            normalizedTags.append("matter")
        }

        if isHTTPOrHTTPS(sourceURL), let parsedURL = URL(string: sourceURL), let host = parsedURL.host?.lowercased() {
            return ImportedLibraryEntry(
                title: cleanTitle,
                author: author,
                domain: host,
                sourceURL: sourceURL,
                tags: normalizedTags,
                note: note,
                blocks: [],
                highlights: highlights,
                publishedAt: publishedAt,
                isArchived: isArchived
            )
        }

        guard !highlights.isEmpty || !frontmatter.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let slug = makeMigrationSlug(from: cleanTitle)
        let projected = MarkdownBlockProjector.project(markdown: frontmatter.body)
        return ImportedLibraryEntry(
            title: cleanTitle,
            author: author,
            domain: "getmatter.com",
            sourceURL: "matter://item/\(slug)",
            tags: normalizedTags,
            note: note,
            blocks: projected.blocks,
            highlights: highlights,
            publishedAt: publishedAt ?? Date(),
            canonicalMarkdown: frontmatter.body,
            isArchived: isArchived
        )
    }

    private static func parseFrontmatterMarkdown(
        _ frontmatter: YAMLFrontmatter,
        fallbackTitle: String
    ) -> ImportedLibraryEntry {
        let projected = MarkdownBlockProjector.project(markdown: frontmatter.body)
        var blocks = projected.blocks
        var detectedTitle = frontmatter.scalars["title"]

        if (detectedTitle == nil || detectedTitle?.isEmpty == true),
           let first = blocks.first,
           first.blockType == "heading",
           first.level == 1,
           !first.plainText.isEmpty {
            detectedTitle = first.plainText
            blocks.removeFirst()
            blocks = blocks.enumerated().map { index, block in
                let seed = !block.plainText.isEmpty ? block.plainText : (block.mediaRef ?? block.blockType)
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

        let title = (detectedTitle?.isEmpty == false ? detectedTitle : nil) ?? cleanMigrationFilenameTitle(fallbackTitle)
        let author = frontmatter.scalars["author"] ?? frontmatter.lists["authors"]?.joined(separator: ", ")
        let rawURL = frontmatter.scalars["url"]
            ?? frontmatter.scalars["source_url"]
            ?? frontmatter.scalars["source"]
            ?? frontmatter.scalars["link"]
            ?? ""

        var tags = frontmatter.lists["tags"] ?? frontmatter.lists["labels"] ?? []
        if let scalarTags = frontmatter.scalars["tags"] ?? frontmatter.scalars["labels"] {
            tags.append(contentsOf: LibraryMigrationCanonicalizer.parseFlexibleTagList(scalarTags))
        }
        tags.append("markdown")
        let normalizedTags = LibraryMigrationCanonicalizer.normalizeTags(tags)

        let note = frontmatter.scalars["note"] ?? frontmatter.scalars["summary"] ?? frontmatter.scalars["description"] ?? ""
        let publishedAt = (frontmatter.scalars["date"] ?? frontmatter.scalars["created"] ?? frontmatter.scalars["saved_at"] ?? frontmatter.scalars["published"])
            .flatMap { BookmarkCSVParser.parseFlexibleDate($0) }
        let isArchived = LibraryMigrationCanonicalizer.parseBoolFlag(frontmatter.scalars["archived"] ?? frontmatter.scalars["status"])
        let isStarred = LibraryMigrationCanonicalizer.parseBoolFlag(frontmatter.scalars["starred"] ?? frontmatter.scalars["favorite"])

        let resolvedSourceURL: String
        let resolvedDomain: String
        if isHTTPOrHTTPS(rawURL), let parsedURL = URL(string: rawURL), let host = parsedURL.host?.lowercased() {
            resolvedSourceURL = rawURL
            resolvedDomain = host
        } else {
            resolvedSourceURL = "readerpod://local/markdown/\(makeMigrationSlug(from: title))"
            resolvedDomain = "local.markdown"
        }

        return ImportedLibraryEntry(
            title: title,
            author: author,
            domain: resolvedDomain,
            sourceURL: resolvedSourceURL,
            tags: normalizedTags,
            note: note,
            blocks: blocks,
            highlights: [],
            publishedAt: publishedAt ?? Date(),
            canonicalMarkdown: frontmatter.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : frontmatter.body,
            isArchived: isArchived,
            isStarred: isStarred
        )
    }

    private static func parseYAMLFrontmatter(_ normalized: String) -> YAMLFrontmatter {
        let lines = normalized.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return YAMLFrontmatter(body: normalized)
        }
        var closingIdx: Int?
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closingIdx = idx
                break
            }
        }
        guard let endIdx = closingIdx else {
            return YAMLFrontmatter(body: normalized)
        }

        var scalars: [String: String] = [:]
        var lists: [String: [String]] = [:]
        var activeListKey: String?

        for line in lines[1..<endIdx] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            if trimmed.hasPrefix("- "), let key = activeListKey {
                let item = unquoteYAML(String(trimmed.dropFirst(2)))
                if !item.isEmpty {
                    lists[key, default: []].append(item)
                }
                continue
            }

            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)

            if rawValue.isEmpty {
                activeListKey = key
            } else if rawValue.hasPrefix("[") && rawValue.hasSuffix("]") {
                activeListKey = nil
                lists[key] = LibraryMigrationCanonicalizer.parseFlexibleTagList(rawValue)
            } else {
                activeListKey = nil
                scalars[key] = unquoteYAML(rawValue)
            }
        }

        let body = lines[(endIdx + 1)...].joined(separator: "\n")
        return YAMLFrontmatter(scalars: scalars, lists: lists, body: body)
    }

    private static func unquoteYAML(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")),
           trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func stripLeadingBullet(_ line: String) -> String {
        var result = line.trimmingCharacters(in: .whitespaces)
        if result.hasPrefix("* ") || result.hasPrefix("- ") || result.hasPrefix("• ") {
            result = String(result.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private static func valueAfterPrefix(_ text: String, prefixes: [String]) -> String? {
        let lower = text.lowercased()
        for prefix in prefixes {
            if lower.hasPrefix(prefix) {
                let value = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }
}

// MARK: - 5. Plain-Text URL List & Text Detector

public enum LibraryMigrationTextParser {
    public static func detectAndParse(
        _ text: String,
        fallbackTitle: String
    ) -> (format: ImportSourceFormat, entries: [ImportedLibraryEntry]) {
        if KindleClippingsParser.isKindleClippings(text) {
            let entries = KindleClippingsParser.parse(text)
            return (.kindleClippings, entries)
        }

        let urlEntries = parsePlainTextURLListIfApplicable(text)
        if !urlEntries.isEmpty {
            return (.urlList, urlEntries)
        }

        let nonEmptyLineCount = text
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .count
        let csvResult = LibraryMigrationCSVParser.detectAndParse(text)
        if !csvResult.entries.isEmpty,
           (csvResult.format != .genericCSV || (csvResult.entries.count >= 2 && nonEmptyLineCount > 0 && csvResult.entries.count * 2 >= nonEmptyLineCount)) {
            return csvResult
        }

        let doc = LocalDocumentParser.parsePlainText(text, fallbackTitle: fallbackTitle)
        return (.plainText, doc.blocks.isEmpty ? [] : [doc])
    }

    /// Parses plain-text URL lists (one URL per line, `Title - URL`, `Title | URL`, or `- [Title](URL)`).
    public static func parsePlainTextURLListIfApplicable(_ text: String) -> [ImportedLibraryEntry] {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let contentLines = normalized
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("//") }

        guard !contentLines.isEmpty else { return [] }

        var entries: [ImportedLibraryEntry] = []
        var matchedLines = 0
        var seen = Set<String>()

        let markdownLinkRegex = #/^[-*•]?\s*\[([^\]]+)\]\((https?://[^\s)]+)\)$/#.ignoresCase()

        for line in contentLines {
            var resolvedURL: String?
            var resolvedTitle: String?

            if let match = line.firstMatch(of: markdownLinkRegex) {
                resolvedTitle = String(match.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
                resolvedURL = String(match.output.2).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if isHTTPOrHTTPS(line) {
                resolvedURL = line
            } else if let extracted = extractFirstHTTPURL(from: line) {
                // Accept `Title - https://...` or `Title | https://...` or `- https://...`
                let prefixPart = line
                    .replacingOccurrences(of: extracted, with: "")
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—|•*<>()")))
                // Avoid misclassifying long prose sentences that happen to contain a link as a URL list
                if prefixPart.count <= 140 {
                    resolvedURL = extracted
                    resolvedTitle = prefixPart.isEmpty ? nil : prefixPart
                }
            }

            if let urlStr = resolvedURL,
               isHTTPOrHTTPS(urlStr),
               let parsedURL = URL(string: urlStr),
               let host = parsedURL.host?.lowercased() {
                matchedLines += 1
                let key = LibraryMigrationCanonicalizer.dedupKey(for: urlStr)
                if seen.insert(key).inserted {
                    let title = (resolvedTitle?.isEmpty == false ? resolvedTitle : nil)
                        ?? BookmarkCSVParser.fallbackTitle(from: parsedURL)
                    entries.append(
                        ImportedLibraryEntry(
                            title: title,
                            author: nil,
                            domain: host,
                            sourceURL: urlStr,
                            tags: [],
                            note: "",
                            blocks: [],
                            highlights: [],
                            publishedAt: nil
                        )
                    )
                }
            }
        }

        guard !entries.isEmpty else { return [] }
        // Require either a single bare URL line or >= 60% of non-comment lines to be URL entries
        let ratio = Double(matchedLines) / Double(contentLines.count)
        guard ratio >= 0.6 else { return [] }
        return entries
    }
}

// MARK: - 6. Hardened ZIP Bundle Auto-Extractor (Omnivore / Readwise / Pocket / Cubox / Matter / Mixed)

public enum LibraryMigrationZIPImporter {
    private static let maxNestedZIPDepth = 2

    private static let supportedInnerExtensions: Set<String> = [
        "csv", "html", "htm", "json", "opml", "xml", "md", "markdown", "txt", "text", "epub", "pdf", "zip"
    ]

    public static func inspectZIP(
        data archiveData: Data,
        filename: String,
        limits: EPUBSecurityLimits = .default
    ) throws -> FileImportInspectionResult {
        var inflationGuard = EPUBStreamingInflationGuard(limits: limits)
        return try inspectZIP(
            data: archiveData,
            filename: filename,
            limits: limits,
            inflationGuard: &inflationGuard,
            nestingDepth: 0
        )
    }

    private static func inspectZIP(
        data archiveData: Data,
        filename: String,
        limits: EPUBSecurityLimits,
        inflationGuard: inout EPUBStreamingInflationGuard,
        nestingDepth: Int
    ) throws -> FileImportInspectionResult {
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

            // Fail closed on ZIP-level encryption (GPBF bit 0 / AES method 99) or truncated Central Directory
            try EPUBImportSecurityPolicy.assertNoZIPEncryptedOrTruncatedEntries(
                in: archiveData,
                enumeratedEntryCount: descriptors.count,
                limits: limits
            )

            // Fail closed on zip-slip traversal (`..`, `%2e%2e`), symlinks, colliding paths, size caps, and header zip-bombs
            let inventory = try EPUBImportSecurityPolicy.validateArchiveInventory(
                archiveBytes: Int64(archiveData.count),
                entries: descriptors,
                limits: limits
            )

            // If this ZIP is actually a valid EPUB package (`mimetype` + `META-INF/container.xml`), parse as EPUB directly
            if inventory.entry(forNormalizedPath: "meta-inf/container.xml") != nil,
               inventory.entry(forNormalizedPath: "mimetype") != nil {
                let epubEntry = try LocalDocumentParser.parseEPUB(data: archiveData, filename: filename, limits: limits)
                let source = DetectedImportSource.make(
                    format: .epubBook,
                    fileName: filename,
                    entries: [epubEntry],
                    isFromZIPBundle: false
                )
                return FileImportInspectionResult(detectedSource: source, entries: [epubEntry])
            }

            // Filter out macOS metadata files AFTER every archive path passed security validation
            let usableFiles = inventory.validatedEntries.filter { !shouldIgnoreSystemMetadataPath($0.normalizedPath) }

            // Stage 1: Detect Omnivore ZIP bundle (`metadata*.json` + optional `content/<slug>.html|.md`)
            let omnivoreMetadataFiles = usableFiles.filter { validated in
                let lower = validated.normalizedPath.lowercased()
                let baseName = URL(fileURLWithPath: lower).lastPathComponent
                return baseName.hasPrefix("metadata") && baseName.hasSuffix(".json")
            }

            if !omnivoreMetadataFiles.isEmpty {
                if let omnivoreResult = try tryParseOmnivoreZIP(
                    archive: archive,
                    metadataFiles: omnivoreMetadataFiles,
                    allUsableFiles: usableFiles,
                    entriesByRawPath: entriesByRawPath,
                    filename: filename,
                    inflationGuard: &inflationGuard
                ) {
                    return omnivoreResult
                }
            }

            // Stage 2: General recursive extraction for Readwise / Pocket / Cubox / Matter / Instapaper / Mixed ZIP bundles
            var collectedEntries: [ImportedLibraryEntry] = []
            var detectedInnerFormats: [ImportSourceFormat] = []

            for validated in usableFiles {
                guard let zipEntry = entriesByRawPath[validated.rawPath] else { continue }
                let ext = URL(fileURLWithPath: validated.normalizedPath).pathExtension.lowercased()
                guard supportedInnerExtensions.contains(ext) else { continue }

                if ext == "zip" && nestingDepth >= maxNestedZIPDepth {
                    continue
                }

                let innerData = try extractEntrySafely(
                    from: archive,
                    entry: zipEntry,
                    normalizedPath: validated.normalizedPath,
                    inflationGuard: &inflationGuard
                )
                guard !innerData.isEmpty else { continue }

                let innerFileName = URL(fileURLWithPath: validated.normalizedPath).lastPathComponent
                if ext == "zip" {
                    let nested = try inspectZIP(
                        data: innerData,
                        filename: innerFileName,
                        limits: limits,
                        inflationGuard: &inflationGuard,
                        nestingDepth: nestingDepth + 1
                    )
                    collectedEntries.append(contentsOf: nested.entries)
                    detectedInnerFormats.append(nested.detectedSource.format)
                } else {
                    do {
                        let innerResult = try FileImportService.inspectData(
                            innerData,
                            filename: innerFileName,
                            archiveLimits: limits
                        )
                        if !innerResult.entries.isEmpty {
                            collectedEntries.append(contentsOf: innerResult.entries)
                            detectedInnerFormats.append(innerResult.detectedSource.format)
                        }
                    } catch let importError as FileImportError {
                        switch importError {
                        case .unsafeArchive, .unsafeEPUB, .encryptedArchive, .drmProtectedEPUB:
                            throw importError
                        default:
                            continue
                        }
                    } catch {
                        // Ignore non-importable auxiliary files inside multi-file export ZIPs.
                        continue
                    }
                }
            }

            let mergedEntries = LibraryMigrationCanonicalizer.deduplicateAndMergeEntries(collectedEntries)
            guard !mergedEntries.isEmpty else {
                throw FileImportError.emptyFile(filename)
            }

            let uniqueInnerFormats = orderedUnique(detectedInnerFormats)
            let primaryFormat = resolveZIPPrimaryFormat(from: uniqueInnerFormats)
            let source = DetectedImportSource.make(
                format: primaryFormat,
                fileName: filename,
                entries: mergedEntries,
                isFromZIPBundle: true,
                innerFormats: uniqueInnerFormats
            )
            return FileImportInspectionResult(detectedSource: source, entries: mergedEntries)
        } catch let securityError as EPUBSecurityError {
            throw mapArchiveSecurityError(securityError, filename: filename)
        }
    }

    private static func tryParseOmnivoreZIP(
        archive: Archive,
        metadataFiles: [EPUBValidatedEntry],
        allUsableFiles: [EPUBValidatedEntry],
        entriesByRawPath: [String: Entry],
        filename: String,
        inflationGuard: inout EPUBStreamingInflationGuard
    ) throws -> FileImportInspectionResult? {
        var omnivoreEntries: [ImportedLibraryEntry] = []
        var slugsByEntryID: [String: String] = [:]
        var confirmedOmnivore = false

        for metaFile in metadataFiles {
            guard let zipEntry = entriesByRawPath[metaFile.rawPath] else { continue }
            let metaData = try extractEntrySafely(
                from: archive,
                entry: zipEntry,
                normalizedPath: metaFile.normalizedPath,
                inflationGuard: &inflationGuard
            )
            let parsed = LibraryMigrationJSONParser.detectAndParse(metaData)
            if parsed.format == .omnivore, !parsed.entries.isEmpty {
                confirmedOmnivore = true
                omnivoreEntries.append(contentsOf: parsed.entries)
                for (entryID, slug) in parsed.omnivoreSlugsByEntryID {
                    slugsByEntryID[entryID] = slug
                }
            }
        }

        guard confirmedOmnivore, !omnivoreEntries.isEmpty else {
            return nil
        }

        // Index inner HTML / Markdown article content files by filename stem (Omnivore `content/<slug>.html` or `<slug>.md`)
        var contentFilesByLowerSlug: [String: EPUBValidatedEntry] = [:]
        for file in allUsableFiles {
            let ext = URL(fileURLWithPath: file.normalizedPath).pathExtension.lowercased()
            guard ext == "html" || ext == "htm" || ext == "md" || ext == "markdown" else { continue }
            let stem = URL(fileURLWithPath: file.normalizedPath)
                .deletingPathExtension()
                .lastPathComponent
                .lowercased()
            if !stem.isEmpty, contentFilesByLowerSlug[stem] == nil {
                contentFilesByLowerSlug[stem] = file
            }
        }

        var enrichedEntries: [ImportedLibraryEntry] = []
        enrichedEntries.reserveCapacity(omnivoreEntries.count)

        for entry in omnivoreEntries {
            guard let rawSlug = slugsByEntryID[entry.id],
                  let contentFile = contentFilesByLowerSlug[
                      URL(fileURLWithPath: rawSlug).deletingPathExtension().lastPathComponent.lowercased()
                  ],
                  let zipEntry = entriesByRawPath[contentFile.rawPath] else {
                enrichedEntries.append(entry)
                continue
            }

            let contentData = try extractEntrySafely(
                from: archive,
                entry: zipEntry,
                normalizedPath: contentFile.normalizedPath,
                inflationGuard: &inflationGuard
            )
            guard let contentText = decodeArchiveText(contentData),
                  !contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                enrichedEntries.append(entry)
                continue
            }

            let ext = URL(fileURLWithPath: contentFile.normalizedPath).pathExtension.lowercased()
            let blocks: [ContentBlock]
            let markdown: String?
            if ext == "md" || ext == "markdown" {
                let parsedMD = LibraryMigrationMarkdownParser.detectAndParse(contentText, fallbackTitle: entry.title)
                blocks = parsedMD.entries.first?.blocks ?? []
                markdown = parsedMD.entries.first?.canonicalMarkdown ?? contentText
            } else {
                let parsedHTML = LocalDocumentParser.parseHTML(contentText, fallbackTitle: entry.title)
                blocks = parsedHTML.blocks
                markdown = parsedHTML.canonicalMarkdown
            }

            enrichedEntries.append(
                ImportedLibraryEntry(
                    id: entry.id,
                    title: entry.title,
                    author: entry.author,
                    domain: entry.domain,
                    sourceURL: entry.sourceURL,
                    tags: entry.tags,
                    note: entry.note,
                    blocks: blocks,
                    highlights: entry.highlights,
                    publishedAt: entry.publishedAt,
                    isFeedSubscription: false,
                    canonicalMarkdown: markdown,
                    isArchived: entry.isArchived,
                    isStarred: entry.isStarred
                )
            )
        }

        let merged = LibraryMigrationCanonicalizer.deduplicateAndMergeEntries(enrichedEntries)
        let source = DetectedImportSource.make(
            format: .omnivore,
            fileName: filename,
            entries: merged,
            isFromZIPBundle: true,
            innerFormats: [.omnivore]
        )
        return FileImportInspectionResult(detectedSource: source, entries: merged)
    }

    private static func extractEntrySafely(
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

    private static func shouldIgnoreSystemMetadataPath(_ normalizedPath: String) -> Bool {
        let lower = normalizedPath.lowercased()
        let fileName = URL(fileURLWithPath: lower).lastPathComponent
        return lower.hasPrefix("__macosx/")
            || lower.contains("/__macosx/")
            || fileName == ".ds_store"
            || fileName == "thumbs.db"
            || fileName.hasPrefix("._")
    }

    private static func resolveZIPPrimaryFormat(from innerFormats: [ImportSourceFormat]) -> ImportSourceFormat {
        guard !innerFormats.isEmpty else { return .zipBundle }
        let specific = innerFormats.filter(\.isSpecificPlatform)
        if specific.count == 1, let only = specific.first {
            return only
        }
        // Group Pocket HTML+CSV or Instapaper CSV+HTML or Readwise Reader+Highlights cleanly
        let platformFamilies = Set(specific.map { $0.localizedDisplayName })
        if platformFamilies.count == 1, let first = specific.first {
            return first
        }
        if innerFormats.count == 1, let only = innerFormats.first {
            return only
        }
        return .zipBundle
    }

    private static func orderedUnique(_ formats: [ImportSourceFormat]) -> [ImportSourceFormat] {
        var seen = Set<ImportSourceFormat>()
        var result: [ImportSourceFormat] = []
        for fmt in formats where seen.insert(fmt).inserted {
            result.append(fmt)
        }
        return result
    }

    private static func mapArchiveSecurityError(_ error: EPUBSecurityError, filename: String) -> FileImportError {
        switch error {
        case .drmProtected, .encryptedEntryForbidden:
            return .encryptedArchive(filename)
        case .emptyArchive, .emptySpineOrContent:
            return .emptyFile(filename)
        case .corruptArchive, .missingContainerManifest, .invalidContainerManifest, .invalidOPFPackage:
            return .invalidArchive(filename)
        case .archiveTooLarge, .tooManyEntries, .symlinkEntryForbidden, .pathTraversalDetected,
             .invalidEntryPath, .duplicateNormalizedPath, .entryTooLarge,
             .totalUncompressedSizeExceeded, .suspiciousCompressionRatio:
            return .unsafeArchive(filename, reason: error.localizedDescription)
        }
    }

    private static func decodeArchiveText(_ data: Data) -> String? {
        String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
    }
}

// MARK: - Private Shared Helpers

private func isHTTPOrHTTPS(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          let scheme = url.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          let host = url.host, !host.isEmpty else {
        return false
    }
    return true
}

private func extractFirstHTTPURL(from text: String) -> String? {
    let urlRegex = #/https?://[^\s<>)"'\]]+/#.ignoresCase()
    guard let match = text.firstMatch(of: urlRegex) else { return nil }
    var candidate = String(match.output)
    while let last = candidate.last, [",", ".", ";", ":", ")", "]"].contains(last) {
        candidate.removeLast()
    }
    return isHTTPOrHTTPS(candidate) ? candidate : nil
}

private func makeMigrationSlug(from text: String) -> String {
    let lowered = text.lowercased()
    let allowed = lowered.map { ch -> Character in
        (ch.isLetter || ch.isNumber) ? ch : "-"
    }
    let collapsed = String(allowed)
        .split(separator: "-")
        .joined(separator: "-")
    return collapsed.isEmpty ? UUID().uuidString.lowercased() : String(collapsed.prefix(64))
}

private func cleanMigrationFilenameTitle(_ raw: String) -> String {
    let cleaned = raw
        .replacingOccurrences(of: "_", with: " ")
        .replacingOccurrences(of: "-", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? String(localized: "Imported Document") : cleaned
}

import Foundation

// MARK: - Canonical Import Source Format (16+ Migration Formats)

/// Canonical auto-detected import format for ReaderPod's on-device library migration engine.
public enum ImportSourceFormat: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case readwiseReader = "readwise_reader"
    case readwiseHighlights = "readwise_highlights"
    case pocketHTML = "pocket_html"
    case pocketCSV = "pocket_csv"
    case instapaperCSV = "instapaper_csv"
    case instapaperHTML = "instapaper_html"
    case omnivore = "omnivore"
    case cubox = "cubox"
    case matter = "matter"
    case raindrop = "raindrop"
    case wallabag = "wallabag"
    case goodLinks = "goodlinks"
    case pinboard = "pinboard"
    case browserBookmarks = "browser_bookmarks"
    case kindleClippings = "kindle_clippings"
    case opml = "opml"
    case markdownDocument = "markdown_document"
    case pdfDocument = "pdf_document"
    case epubBook = "epub_book"
    case urlList = "url_list"
    case genericJSON = "generic_json"
    case genericCSV = "generic_csv"
    case localHTML = "local_html"
    case plainText = "plain_text"
    case zipBundle = "zip_bundle"

    public var id: String { rawValue }

    /// Localized user-facing platform or format name shown in the Pre-Import Preview badge.
    public var localizedDisplayName: String {
        switch self {
        case .readwiseReader:
            return String(localized: "Readwise Reader")
        case .readwiseHighlights:
            return String(localized: "Readwise Highlights")
        case .pocketHTML, .pocketCSV:
            return String(localized: "Pocket")
        case .instapaperCSV, .instapaperHTML:
            return String(localized: "Instapaper")
        case .omnivore:
            return String(localized: "Omnivore")
        case .cubox:
            return String(localized: "Cubox")
        case .matter:
            return String(localized: "Matter")
        case .raindrop:
            return String(localized: "Raindrop.io")
        case .wallabag:
            return String(localized: "Wallabag")
        case .goodLinks:
            return String(localized: "GoodLinks")
        case .pinboard:
            return String(localized: "Pinboard")
        case .browserBookmarks:
            return String(localized: "Browser Bookmarks")
        case .kindleClippings:
            return String(localized: "Kindle Clippings")
        case .opml:
            return String(localized: "OPML Subscriptions")
        case .markdownDocument:
            return String(localized: "Markdown")
        case .pdfDocument:
            return String(localized: "PDF Document")
        case .epubBook:
            return String(localized: "EPUB Book")
        case .urlList:
            return String(localized: "URL List")
        case .genericJSON:
            return String(localized: "JSON Export")
        case .genericCSV:
            return String(localized: "CSV Export")
        case .localHTML:
            return String(localized: "HTML Document")
        case .plainText:
            return String(localized: "Plain Text")
        case .zipBundle:
            return String(localized: "ZIP Archive")
        }
    }

    /// Bundled brand asset name in `Assets.xcassets`, when an official brand asset exists.
    public var brandAssetName: String? {
        switch self {
        case .readwiseReader, .readwiseHighlights:
            return "BrandReadwise"
        case .instapaperCSV, .instapaperHTML:
            return "BrandInstapaper"
        case .kindleClippings:
            return "BrandKindle"
        case .pdfDocument:
            return "BrandPDF"
        default:
            return nil
        }
    }

    /// Valid Apple SF Symbol representing the format when no bundled brand asset applies.
    public var symbolName: String {
        switch self {
        case .readwiseReader, .readwiseHighlights:
            return "highlighter"
        case .pocketHTML, .pocketCSV:
            return "bookmark.fill"
        case .instapaperCSV, .instapaperHTML:
            return "doc.text"
        case .omnivore:
            return "books.vertical"
        case .cubox:
            return "cube.box"
        case .matter:
            return "text.quote"
        case .raindrop:
            return "drop"
        case .wallabag:
            return "archivebox"
        case .goodLinks:
            return "link.circle"
        case .pinboard:
            return "pin"
        case .browserBookmarks:
            return "safari"
        case .kindleClippings:
            return "book.closed"
        case .opml:
            return "dot.radiowaves.up.forward"
        case .markdownDocument:
            return "doc.richtext"
        case .pdfDocument:
            return "doc.fill"
        case .epubBook:
            return "book"
        case .urlList:
            return "list.bullet"
        case .genericJSON:
            return "curlybraces"
        case .genericCSV:
            return "tablecells"
        case .localHTML:
            return "globe"
        case .plainText:
            return "doc.plaintext"
        case .zipBundle:
            return "doc.zipper"
        }
    }

    /// Whether this format identifies a specific read-it-later / book / RSS source rather than a generic file container.
    public var isSpecificPlatform: Bool {
        switch self {
        case .genericJSON, .genericCSV, .localHTML, .plainText, .zipBundle:
            return false
        default:
            return true
        }
    }
}

// MARK: - Detected Import Source Metadata & Counts

/// Structured format detection and content counts produced before committing an import.
public struct DetectedImportSource: Equatable, Hashable, Sendable {
    public let format: ImportSourceFormat
    public let fileName: String
    public let isFromZIPBundle: Bool
    public let innerFormats: [ImportSourceFormat]
    public let articlesCount: Int
    public let highlightsCount: Int
    public let feedsCount: Int
    public let duplicateCount: Int
    public let tagsCount: Int
    public let archivedCount: Int

    public init(
        format: ImportSourceFormat,
        fileName: String,
        isFromZIPBundle: Bool = false,
        innerFormats: [ImportSourceFormat] = [],
        articlesCount: Int = 0,
        highlightsCount: Int = 0,
        feedsCount: Int = 0,
        duplicateCount: Int = 0,
        tagsCount: Int = 0,
        archivedCount: Int = 0
    ) {
        self.format = format
        self.fileName = fileName
        self.isFromZIPBundle = isFromZIPBundle
        self.innerFormats = innerFormats
        self.articlesCount = articlesCount
        self.highlightsCount = highlightsCount
        self.feedsCount = feedsCount
        self.duplicateCount = duplicateCount
        self.tagsCount = tagsCount
        self.archivedCount = archivedCount
    }

    public var localizedDisplayName: String {
        format.localizedDisplayName
    }

    public var symbolName: String {
        format.symbolName
    }

    public var brandAssetName: String? {
        format.brandAssetName
    }

    /// Returns a copy with duplicate count updated against the live library store.
    public func withDuplicateCount(_ count: Int) -> DetectedImportSource {
        DetectedImportSource(
            format: format,
            fileName: fileName,
            isFromZIPBundle: isFromZIPBundle,
            innerFormats: innerFormats,
            articlesCount: articlesCount,
            highlightsCount: highlightsCount,
            feedsCount: feedsCount,
            duplicateCount: max(0, count),
            tagsCount: tagsCount,
            archivedCount: archivedCount
        )
    }

    /// Computes content counts directly from parsed entries.
    public static func make(
        format: ImportSourceFormat,
        fileName: String,
        entries: [ImportedLibraryEntry],
        isFromZIPBundle: Bool = false,
        innerFormats: [ImportSourceFormat] = [],
        duplicateCount: Int = 0
    ) -> DetectedImportSource {
        var articles = 0
        var highlights = 0
        var feeds = 0
        var archived = 0
        var uniqueTags = Set<String>()

        for entry in entries {
            if entry.isFeedSubscription {
                feeds += 1
            } else {
                articles += 1
                if entry.isArchived {
                    archived += 1
                }
            }
            highlights += entry.highlights.count
            for tag in entry.tags {
                let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalized.isEmpty {
                    uniqueTags.insert(normalized)
                }
            }
        }

        return DetectedImportSource(
            format: format,
            fileName: fileName,
            isFromZIPBundle: isFromZIPBundle,
            innerFormats: innerFormats,
            articlesCount: articles,
            highlightsCount: highlights,
            feedsCount: feeds,
            duplicateCount: duplicateCount,
            tagsCount: uniqueTags.count,
            archivedCount: archived
        )
    }
}

// MARK: - Inspection & Pre-Import Preview Models

/// Off-MainActor result of parsing a user-selected file or data buffer.
public struct FileImportInspectionResult: Equatable, Sendable {
    public let detectedSource: DetectedImportSource
    public let entries: [ImportedLibraryEntry]

    public init(detectedSource: DetectedImportSource, entries: [ImportedLibraryEntry]) {
        self.detectedSource = detectedSource
        self.entries = entries
    }

    public var articlesCount: Int { detectedSource.articlesCount }
    public var highlightsCount: Int { detectedSource.highlightsCount }
    public var feedsCount: Int { detectedSource.feedsCount }
    public var duplicateCount: Int { detectedSource.duplicateCount }
    public var tagsCount: Int { detectedSource.tagsCount }
    public var archivedCount: Int { detectedSource.archivedCount }
}

/// Store-aware preview presented in the Pre-Import Preview Confirmation Sheet before committing.
public struct FileImportPreview: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let stagedPrivateFileURL: URL?
    public let detectedSource: DetectedImportSource
    public let entries: [ImportedLibraryEntry]
    public let newArticlesCount: Int
    public let newHighlightsCount: Int
    public let newFeedsCount: Int

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        stagedPrivateFileURL: URL? = nil,
        detectedSource: DetectedImportSource,
        entries: [ImportedLibraryEntry],
        newArticlesCount: Int,
        newHighlightsCount: Int,
        newFeedsCount: Int
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.stagedPrivateFileURL = stagedPrivateFileURL
        self.detectedSource = detectedSource
        self.entries = entries
        self.newArticlesCount = newArticlesCount
        self.newHighlightsCount = newHighlightsCount
        self.newFeedsCount = newFeedsCount
    }

    public var articlesCount: Int { detectedSource.articlesCount }
    public var highlightsCount: Int { detectedSource.highlightsCount }
    public var feedsCount: Int { detectedSource.feedsCount }
    public var duplicateCount: Int { detectedSource.duplicateCount }
    public var tagsCount: Int { detectedSource.tagsCount }
    public var archivedCount: Int { detectedSource.archivedCount }

    public var hasNewContent: Bool {
        newArticlesCount > 0 || newHighlightsCount > 0 || newFeedsCount > 0 || stagedPrivateFileURL != nil
    }

    /// Removes any temporary staged copy created for private PDF/EPUB preview confirmation.
    public func cleanupStagedFile() {
        guard let stagedPrivateFileURL else { return }
        let directory = stagedPrivateFileURL.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - Supported Apps Catalog (16+ Formats Reference)

public enum SupportedImportCategory: String, CaseIterable, Identifiable, Sendable {
    case readItLater
    case rssAndFeeds
    case booksAndHighlights
    case browsersAndFiles

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .readItLater:
            return String(localized: "Read-It-Later Apps")
        case .rssAndFeeds:
            return String(localized: "RSS & News Readers")
        case .booksAndHighlights:
            return String(localized: "Books & Highlights")
        case .browsersAndFiles:
            return String(localized: "Browsers & Files")
        }
    }
}

public struct SupportedImportAppEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let category: SupportedImportCategory
    public let format: ImportSourceFormat
    public let name: String
    public let fileTypesSummary: String
    public let detail: String
    public let searchKeywords: [String]

    public var brandAssetName: String? { format.brandAssetName }
    public var symbolName: String { format.symbolName }

    public func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        if name.lowercased().contains(trimmed)
            || fileTypesSummary.lowercased().contains(trimmed)
            || detail.lowercased().contains(trimmed) {
            return true
        }
        return searchKeywords.contains { $0.lowercased().contains(trimmed) }
    }

    public static var catalog: [SupportedImportAppEntry] {
        [
            // Read-It-Later Apps
            SupportedImportAppEntry(
                id: "readwise-reader",
                category: .readItLater,
                format: .readwiseReader,
                name: String(localized: "Readwise Reader"),
                fileTypesSummary: "CSV · ZIP",
                detail: String(localized: "Saved articles, tags, locations, and notes"),
                searchKeywords: ["readwise", "reader", "csv", "zip", "archive"]
            ),
            SupportedImportAppEntry(
                id: "pocket",
                category: .readItLater,
                format: .pocketHTML,
                name: String(localized: "Pocket"),
                fileTypesSummary: "HTML · CSV · ZIP",
                detail: String(localized: "Unread queue, archive, and tags"),
                searchKeywords: ["pocket", "ril_export", "html", "csv", "zip"]
            ),
            SupportedImportAppEntry(
                id: "instapaper",
                category: .readItLater,
                format: .instapaperCSV,
                name: String(localized: "Instapaper"),
                fileTypesSummary: "CSV · HTML",
                detail: String(localized: "Folders, highlights, starred items, and tags"),
                searchKeywords: ["instapaper", "csv", "html", "folders"]
            ),
            SupportedImportAppEntry(
                id: "omnivore",
                category: .readItLater,
                format: .omnivore,
                name: String(localized: "Omnivore"),
                fileTypesSummary: "JSON · ZIP",
                detail: String(localized: "Metadata, labels, highlights, and full articles"),
                searchKeywords: ["omnivore", "json", "zip", "metadata", "labels"]
            ),
            SupportedImportAppEntry(
                id: "cubox",
                category: .readItLater,
                format: .cubox,
                name: String(localized: "Cubox"),
                fileTypesSummary: "HTML · CSV · JSON · ZIP",
                detail: String(localized: "Bookmarks, collections, tags, and annotations"),
                searchKeywords: ["cubox", "html", "csv", "json", "zip", "收藏夹"]
            ),
            SupportedImportAppEntry(
                id: "matter",
                category: .readItLater,
                format: .matter,
                name: String(localized: "Matter"),
                fileTypesSummary: "Markdown · CSV · ZIP",
                detail: String(localized: "Saved articles, highlights, notes, and tags"),
                searchKeywords: ["matter", "markdown", "md", "csv", "zip"]
            ),
            SupportedImportAppEntry(
                id: "raindrop",
                category: .readItLater,
                format: .raindrop,
                name: String(localized: "Raindrop.io"),
                fileTypesSummary: "CSV · HTML",
                detail: String(localized: "Collections, excerpts, highlights, and favorites"),
                searchKeywords: ["raindrop", "raindrop.io", "csv", "html", "collections"]
            ),
            SupportedImportAppEntry(
                id: "wallabag",
                category: .readItLater,
                format: .wallabag,
                name: String(localized: "Wallabag"),
                fileTypesSummary: "JSON",
                detail: String(localized: "Articles, archive state, stars, and annotations"),
                searchKeywords: ["wallabag", "json", "annotations", "self-hosted"]
            ),
            SupportedImportAppEntry(
                id: "goodlinks",
                category: .readItLater,
                format: .goodLinks,
                name: String(localized: "GoodLinks"),
                fileTypesSummary: "JSON",
                detail: String(localized: "Links, read state, summaries, stars, and tags"),
                searchKeywords: ["goodlinks", "json", "ios", "mac"]
            ),
            SupportedImportAppEntry(
                id: "pinboard",
                category: .readItLater,
                format: .pinboard,
                name: String(localized: "Pinboard"),
                fileTypesSummary: "JSON",
                detail: String(localized: "Bookmarks, to-read state, notes, and tags"),
                searchKeywords: ["pinboard", "json", "bookmarks", "toread"]
            ),

            // RSS & News Readers
            SupportedImportAppEntry(
                id: "opml",
                category: .rssAndFeeds,
                format: .opml,
                name: String(localized: "OPML 1.0 / 2.0"),
                fileTypesSummary: "OPML · XML",
                detail: String(localized: "Feedly, Inoreader, Reeder, NetNewsWire, Folo, Miniflux, FreshRSS"),
                searchKeywords: [
                    "opml", "xml", "rss", "atom", "rsshub",
                    "feedly", "inoreader", "reeder", "netnewswire", "folo", "miniflux", "freshrss"
                ]
            ),

            // Books & Highlights
            SupportedImportAppEntry(
                id: "readwise-highlights",
                category: .booksAndHighlights,
                format: .readwiseHighlights,
                name: String(localized: "Readwise Highlights"),
                fileTypesSummary: "CSV · JSON · ZIP",
                detail: String(localized: "Book and article highlights, notes, and locations"),
                searchKeywords: ["readwise", "highlights", "books", "csv", "json"]
            ),
            SupportedImportAppEntry(
                id: "kindle-clippings",
                category: .booksAndHighlights,
                format: .kindleClippings,
                name: String(localized: "Kindle Clippings"),
                fileTypesSummary: "My Clippings.txt",
                detail: String(localized: "English and Chinese Kindle highlights and notes"),
                searchKeywords: ["kindle", "clippings", "txt", "amazon", "标注", "笔记"]
            ),
            SupportedImportAppEntry(
                id: "epub",
                category: .booksAndHighlights,
                format: .epubBook,
                name: String(localized: "EPUB Books"),
                fileTypesSummary: "EPUB",
                detail: String(localized: "DRM-free books with chapter navigation"),
                searchKeywords: ["epub", "ebook", "book"]
            ),
            SupportedImportAppEntry(
                id: "pdf",
                category: .booksAndHighlights,
                format: .pdfDocument,
                name: String(localized: "PDF Documents"),
                fileTypesSummary: "PDF",
                detail: String(localized: "Original layout and on-device text extraction"),
                searchKeywords: ["pdf", "document", "paper"]
            ),

            // Browsers & Files
            SupportedImportAppEntry(
                id: "browser-bookmarks",
                category: .browsersAndFiles,
                format: .browserBookmarks,
                name: String(localized: "Browser Bookmarks"),
                fileTypesSummary: "HTML",
                detail: String(localized: "Chrome, Safari, Firefox, and Arc Netscape HTML"),
                searchKeywords: ["chrome", "safari", "firefox", "arc", "netscape", "bookmarks", "html"]
            ),
            SupportedImportAppEntry(
                id: "markdown",
                category: .browsersAndFiles,
                format: .markdownDocument,
                name: String(localized: "Markdown & Frontmatter"),
                fileTypesSummary: "MD · Markdown",
                detail: String(localized: "Notes and essays with YAML frontmatter metadata"),
                searchKeywords: ["markdown", "md", "yaml", "frontmatter", "obsidian"]
            ),
            SupportedImportAppEntry(
                id: "url-list-and-generic",
                category: .browsersAndFiles,
                format: .urlList,
                name: String(localized: "URL Lists, JSON & CSV"),
                fileTypesSummary: "TXT · JSON · CSV · HTML",
                detail: String(localized: "Plain-text link lists and generic structured exports"),
                searchKeywords: ["url", "links", "txt", "json", "csv", "html"]
            ),
            SupportedImportAppEntry(
                id: "zip-bundle",
                category: .browsersAndFiles,
                format: .zipBundle,
                name: String(localized: "ZIP Export Bundles"),
                fileTypesSummary: "ZIP",
                detail: String(localized: "Auto-extracts Omnivore, Readwise, Pocket, Cubox, and Matter ZIPs"),
                searchKeywords: ["zip", "archive", "bundle", "omnivore", "readwise", "pocket", "cubox", "matter"]
            )
        ]
    }
}

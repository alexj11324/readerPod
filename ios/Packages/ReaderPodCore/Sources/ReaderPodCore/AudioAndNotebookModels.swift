import Foundation
import GRDB

public enum ReaderTheme: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case light
    case dark
    case sepia
    case pureBlack = "pure_black"
}

public enum AudioLanguageMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case original
    case translated
}

public enum HighlightColor: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case yellow
    case blue
    case green
    case pink
    case purple
}

public enum AnnotationKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case highlight
    case note
    case bookmark
}

public enum AudioTrackStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case queued
    case synthesizing
    case partial
    case ready
    case failed
    case cancelled
}

public enum AudioSegmentStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case queued
    case synthesizing
    case ready
    case failed
    case cancelled
}

public struct HighlightRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable, Identifiable {
    public static let databaseTableName = "local_highlights"

    public var id: String
    public var libraryItemID: String
    public var articleID: String
    public var contentVersion: Int
    public var kind: String
    public var startLocatorID: String
    public var endLocatorID: String
    public var startOffset: Int
    public var endOffset: Int
    public var quotedText: String
    public var prefixContext: String?
    public var suffixContext: String?
    public var track: String
    public var presentationStyle: String
    public var noteBody: String
    public var color: String
    public var viewLanguage: String
    public var viewMode: String
    public var version: Int
    public var hasConflict: Bool
    public var syncStatus: String
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, libraryItemID, articleID, contentVersion, kind
        case startLocatorID, endLocatorID, startOffset, endOffset
        case quotedText, prefixContext, suffixContext, track, presentationStyle
        case noteBody, color, viewLanguage, viewMode, version
        case hasConflict, syncStatus, createdAt, updatedAt, deletedAt
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        libraryItemID: String,
        articleID: String,
        contentVersion: Int = 1,
        kind: AnnotationKind = .highlight,
        startLocatorID: String,
        endLocatorID: String? = nil,
        startOffset: Int = 0,
        endOffset: Int = 0,
        quotedText: String,
        prefixContext: String? = nil,
        suffixContext: String? = nil,
        track: HighlightTrack = .original,
        presentationStyle: HighlightPresentationStyle = .highlight,
        noteBody: String = "",
        color: HighlightColor = .yellow,
        viewLanguage: String = "en",
        viewMode: ReadingDisplayMode = .original,
        version: Int = 1,
        hasConflict: Bool = false,
        syncStatus: String = "pending_upsert",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.libraryItemID = libraryItemID
        self.articleID = articleID
        self.contentVersion = contentVersion
        self.kind = kind.rawValue
        self.startLocatorID = startLocatorID
        self.endLocatorID = endLocatorID ?? startLocatorID
        self.startOffset = max(0, startOffset)
        self.endOffset = max(self.startOffset, endOffset)
        self.quotedText = quotedText
        self.prefixContext = prefixContext?.isEmpty == true ? nil : prefixContext
        self.suffixContext = suffixContext?.isEmpty == true ? nil : suffixContext
        self.track = track.rawValue
        self.presentationStyle = presentationStyle.rawValue
        self.noteBody = noteBody
        self.color = color.rawValue
        self.viewLanguage = viewLanguage
        self.viewMode = viewMode.rawValue
        self.version = max(1, version)
        self.hasConflict = hasConflict
        self.syncStatus = syncStatus
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.libraryItemID = try c.decode(String.self, forKey: .libraryItemID)
        self.articleID = try c.decode(String.self, forKey: .articleID)
        self.contentVersion = try c.decodeIfPresent(Int.self, forKey: .contentVersion) ?? 1
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? AnnotationKind.highlight.rawValue
        self.startLocatorID = try c.decode(String.self, forKey: .startLocatorID)
        self.endLocatorID = try c.decodeIfPresent(String.self, forKey: .endLocatorID) ?? self.startLocatorID
        self.startOffset = max(0, try c.decodeIfPresent(Int.self, forKey: .startOffset) ?? 0)
        self.endOffset = max(self.startOffset, try c.decodeIfPresent(Int.self, forKey: .endOffset) ?? self.startOffset)
        self.quotedText = try c.decodeIfPresent(String.self, forKey: .quotedText) ?? ""
        self.prefixContext = try c.decodeIfPresent(String.self, forKey: .prefixContext)
        self.suffixContext = try c.decodeIfPresent(String.self, forKey: .suffixContext)
        self.track = try c.decodeIfPresent(String.self, forKey: .track) ?? HighlightTrack.original.rawValue
        self.presentationStyle = try c.decodeIfPresent(String.self, forKey: .presentationStyle) ?? HighlightPresentationStyle.highlight.rawValue
        self.noteBody = try c.decodeIfPresent(String.self, forKey: .noteBody) ?? ""
        self.color = try c.decodeIfPresent(String.self, forKey: .color) ?? HighlightColor.yellow.rawValue
        self.viewLanguage = try c.decodeIfPresent(String.self, forKey: .viewLanguage) ?? "en"
        self.viewMode = try c.decodeIfPresent(String.self, forKey: .viewMode) ?? ReadingDisplayMode.original.rawValue
        self.version = max(1, try c.decodeIfPresent(Int.self, forKey: .version) ?? 1)
        self.hasConflict = try c.decodeIfPresent(Bool.self, forKey: .hasConflict) ?? false
        self.syncStatus = try c.decodeIfPresent(String.self, forKey: .syncStatus) ?? "pending_upsert"
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? self.createdAt
        self.deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
    }

    public var annotationKind: AnnotationKind {
        get { AnnotationKind(rawValue: kind) ?? .highlight }
        set { kind = newValue.rawValue }
    }

    public var highlightColor: HighlightColor {
        get { HighlightColor(rawValue: color) ?? .yellow }
        set { color = newValue.rawValue }
    }

    public var displayMode: ReadingDisplayMode {
        get { ReadingDisplayMode(rawValue: viewMode) ?? .original }
        set { viewMode = newValue.rawValue }
    }

    public var highlightTrack: HighlightTrack {
        get { HighlightTrack(rawValue: track) ?? .original }
        set { track = newValue.rawValue }
    }

    public var highlightPresentationStyle: HighlightPresentationStyle {
        get { HighlightPresentationStyle(rawValue: presentationStyle) ?? .highlight }
        set { presentationStyle = newValue.rawValue }
    }

    public var isDeleted: Bool {
        deletedAt != nil
    }

    public func toHighlightAnchor() -> HighlightAnchor {
        let length = endOffset > startOffset ? (endOffset - startOffset) : nil
        return HighlightAnchor(
            locatorID: startLocatorID,
            utf16Start: length != nil ? startOffset : nil,
            utf16Length: length,
            quotedText: quotedText,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            track: highlightTrack,
            viewLanguage: viewLanguage,
            contentVersion: contentVersion
        )
    }
}

/// GRDB record backed by the `highlights` table (introduced in `v8_notebook_highlights`),
/// replacing unbounded `UserDefaults` JSON blob persistence for Highlights & Notebook (Rule D3).
public struct NotebookHighlightRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Hashable, Sendable, Identifiable {
    public static let databaseTableName = "highlights"

    public var id: String
    public var articleID: String
    public var locatorID: String
    public var quote: String
    public var note: String
    public var color: String
    public var createdAt: Date
    public var updatedAt: Date
    public var utf16Start: Int?
    public var utf16End: Int?
    public var isDeleted: Bool
    public var itemID: String
    public var articleTitle: String
    public var sourceDomain: String
    public var prefixContext: String?
    public var suffixContext: String?
    public var track: String?
    public var contentVersion: Int
    public var presentationStyle: String
    public var viewLanguage: String

    enum CodingKeys: String, CodingKey {
        case id
        case articleID = "article_id"
        case locatorID = "locator_id"
        case quote
        case note
        case color
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case utf16Start = "utf16_start"
        case utf16End = "utf16_end"
        case isDeleted = "is_deleted"
        case itemID = "item_id"
        case articleTitle = "article_title"
        case sourceDomain = "source_domain"
        case prefixContext = "prefix_context"
        case suffixContext = "suffix_context"
        case track
        case contentVersion = "content_version"
        case presentationStyle = "presentation_style"
        case viewLanguage = "view_language"
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        articleID: String,
        locatorID: String,
        quote: String,
        note: String = "",
        color: HighlightColor = .yellow,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        utf16Start: Int? = nil,
        utf16End: Int? = nil,
        isDeleted: Bool = false,
        itemID: String = "",
        articleTitle: String = "",
        sourceDomain: String = "",
        prefixContext: String? = nil,
        suffixContext: String? = nil,
        track: HighlightTrack? = .original,
        contentVersion: Int = 1,
        presentationStyle: HighlightPresentationStyle = .highlight,
        viewLanguage: String = "en"
    ) {
        self.id = id
        self.articleID = articleID
        self.locatorID = locatorID
        self.quote = quote
        self.note = note
        self.color = color.rawValue
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        if let start = utf16Start, let end = utf16End, start >= 0, end > start {
            self.utf16Start = start
            self.utf16End = end
        } else {
            self.utf16Start = nil
            self.utf16End = nil
        }
        self.isDeleted = isDeleted
        self.itemID = itemID
        self.articleTitle = articleTitle
        self.sourceDomain = sourceDomain
        self.prefixContext = prefixContext?.isEmpty == true ? nil : prefixContext
        self.suffixContext = suffixContext?.isEmpty == true ? nil : suffixContext
        self.track = track?.rawValue
        self.contentVersion = max(1, contentVersion)
        self.presentationStyle = presentationStyle.rawValue
        self.viewLanguage = viewLanguage
    }

    public init(from record: HighlightRecord, articleTitle: String = "", sourceDomain: String = "") {
        let hasRange = record.endOffset > record.startOffset
        self.init(
            id: record.id,
            articleID: record.articleID,
            locatorID: record.startLocatorID,
            quote: record.quotedText,
            note: record.noteBody,
            color: record.highlightColor,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            utf16Start: hasRange ? record.startOffset : nil,
            utf16End: hasRange ? record.endOffset : nil,
            isDeleted: record.isDeleted,
            itemID: record.libraryItemID,
            articleTitle: articleTitle,
            sourceDomain: sourceDomain,
            prefixContext: record.prefixContext,
            suffixContext: record.suffixContext,
            track: record.highlightTrack,
            contentVersion: record.contentVersion,
            presentationStyle: record.highlightPresentationStyle,
            viewLanguage: record.viewLanguage
        )
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.articleID = try container.decode(String.self, forKey: .articleID)
        self.locatorID = try container.decode(String.self, forKey: .locatorID)
        self.quote = try container.decodeIfPresent(String.self, forKey: .quote) ?? ""
        self.note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        self.color = try container.decodeIfPresent(String.self, forKey: .color) ?? HighlightColor.yellow.rawValue
        let decodedCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.createdAt = decodedCreatedAt
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? decodedCreatedAt
        let rawStart = try container.decodeIfPresent(Int.self, forKey: .utf16Start)
        let rawEnd = try container.decodeIfPresent(Int.self, forKey: .utf16End)
        if let start = rawStart, let end = rawEnd, start >= 0, end > start {
            self.utf16Start = start
            self.utf16End = end
        } else {
            self.utf16Start = nil
            self.utf16End = nil
        }
        self.isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        self.itemID = try container.decodeIfPresent(String.self, forKey: .itemID) ?? ""
        self.articleTitle = try container.decodeIfPresent(String.self, forKey: .articleTitle) ?? ""
        self.sourceDomain = try container.decodeIfPresent(String.self, forKey: .sourceDomain) ?? ""
        let rawPrefix = try container.decodeIfPresent(String.self, forKey: .prefixContext)
        self.prefixContext = rawPrefix?.isEmpty == true ? nil : rawPrefix
        let rawSuffix = try container.decodeIfPresent(String.self, forKey: .suffixContext)
        self.suffixContext = rawSuffix?.isEmpty == true ? nil : rawSuffix
        let rawTrack = try container.decodeIfPresent(String.self, forKey: .track)
        self.track = rawTrack?.isEmpty == true ? nil : rawTrack
        self.contentVersion = max(1, try container.decodeIfPresent(Int.self, forKey: .contentVersion) ?? 1)
        self.presentationStyle = try container.decodeIfPresent(String.self, forKey: .presentationStyle)
            ?? HighlightPresentationStyle.highlight.rawValue
        self.viewLanguage = try container.decodeIfPresent(String.self, forKey: .viewLanguage) ?? "en"
    }

    public var utf16Length: Int? {
        guard let start = utf16Start, let end = utf16End, start >= 0, end > start else {
            return nil
        }
        return end - start
    }

    public var highlightColor: HighlightColor {
        get { HighlightColor(rawValue: color) ?? .yellow }
        set { color = newValue.rawValue }
    }

    public var highlightTrack: HighlightTrack {
        get { track.flatMap(HighlightTrack.init(rawValue:)) ?? .original }
        set { track = newValue.rawValue }
    }

    public var isLegacyTrackInferred: Bool {
        track.flatMap(HighlightTrack.init(rawValue:)) == nil
    }

    public var highlightPresentationStyle: HighlightPresentationStyle {
        get { HighlightPresentationStyle(rawValue: presentationStyle) ?? .highlight }
        set { presentationStyle = newValue.rawValue }
    }

    public func toHighlightAnchor() -> HighlightAnchor {
        HighlightAnchor(
            locatorID: locatorID,
            utf16Start: utf16Length != nil ? utf16Start : nil,
            utf16Length: utf16Length,
            quotedText: quote,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            track: highlightTrack,
            viewLanguage: viewLanguage,
            contentVersion: contentVersion
        )
    }
}

/// Codable bridge matching legacy `UserDefaults` JSON highlight arrays (`PersistedAnnotationDTO`
/// camelCase format as well as snake_case highlight JSON payloads) for lossless migration into GRDB.
public struct LegacyHighlightPayload: Codable, Equatable, Sendable {
    public let id: String
    public let itemID: String
    public let articleID: String
    public let articleTitle: String
    public let sourceDomain: String
    public let locatorID: String
    public let utf16Start: Int?
    public let utf16Length: Int?
    public let utf16End: Int?
    public let quotedText: String
    public let prefixContext: String?
    public let suffixContext: String?
    public let trackRaw: String?
    public let contentVersion: Int
    public let presentationStyleRaw: String
    public let noteBody: String
    public let colorRaw: String
    public let viewLanguage: String
    public let isDeleted: Bool
    public let createdAt: Date
    public let updatedAt: Date

    private enum EncodeKeys: String, CodingKey {
        case id, itemID, articleID, articleTitle, sourceDomain, locatorID
        case utf16Start, utf16Length, quotedText, prefixContext, suffixContext
        case trackRaw, contentVersion, presentationStyleRaw
        case noteBody, colorRaw, viewLanguage, createdAt, updatedAt
    }

    private enum DecodeKeys: String, CodingKey {
        case id
        case itemID, item_id
        case articleID, article_id
        case articleTitle, article_title
        case sourceDomain, source_domain
        case locatorID, locator_id
        case utf16Start, utf16_start
        case utf16Length, utf16_length
        case utf16End, utf16_end
        case quotedText, quote
        case prefixContext, prefix_context
        case suffixContext, suffix_context
        case trackRaw, track
        case contentVersion, content_version
        case presentationStyleRaw, presentation_style
        case noteBody, note
        case colorRaw, color
        case viewLanguage, view_language
        case isDeleted, is_deleted
        case createdAt, created_at
        case updatedAt, updated_at
    }

    public init(
        id: String,
        itemID: String = "",
        articleID: String,
        articleTitle: String = "",
        sourceDomain: String = "",
        locatorID: String,
        utf16Start: Int? = nil,
        utf16Length: Int? = nil,
        utf16End: Int? = nil,
        quotedText: String,
        prefixContext: String? = nil,
        suffixContext: String? = nil,
        trackRaw: String? = nil,
        contentVersion: Int = 1,
        presentationStyleRaw: String = HighlightPresentationStyle.highlight.rawValue,
        noteBody: String = "",
        colorRaw: String = HighlightColor.yellow.rawValue,
        viewLanguage: String = "en",
        isDeleted: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.itemID = itemID
        self.articleID = articleID
        self.articleTitle = articleTitle
        self.sourceDomain = sourceDomain
        self.locatorID = locatorID
        self.utf16Start = utf16Start
        self.utf16Length = utf16Length
        self.utf16End = utf16End
        self.quotedText = quotedText
        self.prefixContext = prefixContext
        self.suffixContext = suffixContext
        self.trackRaw = trackRaw
        self.contentVersion = max(1, contentVersion)
        self.presentationStyleRaw = presentationStyleRaw
        self.noteBody = noteBody
        self.colorRaw = colorRaw
        self.viewLanguage = viewLanguage
        self.isDeleted = isDeleted
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: DecodeKeys.self)
        self.id = try container.decode(String.self, forKey: .id)

        let decodedItemID = try container.decodeIfPresent(String.self, forKey: .itemID)
            ?? container.decodeIfPresent(String.self, forKey: .item_id)
            ?? ""
        self.itemID = decodedItemID

        if let explicitArticleID = try container.decodeIfPresent(String.self, forKey: .articleID)
            ?? container.decodeIfPresent(String.self, forKey: .article_id) {
            self.articleID = explicitArticleID
        } else if !decodedItemID.isEmpty {
            self.articleID = decodedItemID
        } else {
            throw DecodingError.keyNotFound(
                DecodeKeys.articleID,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing articleID / article_id in legacy highlight payload"
                )
            )
        }

        if let decodedLocator = try container.decodeIfPresent(String.self, forKey: .locatorID)
            ?? container.decodeIfPresent(String.self, forKey: .locator_id) {
            self.locatorID = decodedLocator
        } else {
            throw DecodingError.keyNotFound(
                DecodeKeys.locatorID,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing locatorID / locator_id in legacy highlight payload"
                )
            )
        }

        self.articleTitle = try container.decodeIfPresent(String.self, forKey: .articleTitle)
            ?? container.decodeIfPresent(String.self, forKey: .article_title)
            ?? ""
        self.sourceDomain = try container.decodeIfPresent(String.self, forKey: .sourceDomain)
            ?? container.decodeIfPresent(String.self, forKey: .source_domain)
            ?? ""
        self.utf16Start = try container.decodeIfPresent(Int.self, forKey: .utf16Start)
            ?? container.decodeIfPresent(Int.self, forKey: .utf16_start)
        self.utf16Length = try container.decodeIfPresent(Int.self, forKey: .utf16Length)
            ?? container.decodeIfPresent(Int.self, forKey: .utf16_length)
        self.utf16End = try container.decodeIfPresent(Int.self, forKey: .utf16End)
            ?? container.decodeIfPresent(Int.self, forKey: .utf16_end)
        self.quotedText = try container.decodeIfPresent(String.self, forKey: .quotedText)
            ?? container.decodeIfPresent(String.self, forKey: .quote)
            ?? ""
        self.prefixContext = try container.decodeIfPresent(String.self, forKey: .prefixContext)
            ?? container.decodeIfPresent(String.self, forKey: .prefix_context)
        self.suffixContext = try container.decodeIfPresent(String.self, forKey: .suffixContext)
            ?? container.decodeIfPresent(String.self, forKey: .suffix_context)
        self.trackRaw = try container.decodeIfPresent(String.self, forKey: .trackRaw)
            ?? container.decodeIfPresent(String.self, forKey: .track)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .contentVersion)
            ?? container.decodeIfPresent(Int.self, forKey: .content_version)
            ?? 1
        self.contentVersion = max(1, decodedVersion)
        self.presentationStyleRaw = try container.decodeIfPresent(String.self, forKey: .presentationStyleRaw)
            ?? container.decodeIfPresent(String.self, forKey: .presentation_style)
            ?? HighlightPresentationStyle.highlight.rawValue
        self.noteBody = try container.decodeIfPresent(String.self, forKey: .noteBody)
            ?? container.decodeIfPresent(String.self, forKey: .note)
            ?? ""
        self.colorRaw = try container.decodeIfPresent(String.self, forKey: .colorRaw)
            ?? container.decodeIfPresent(String.self, forKey: .color)
            ?? HighlightColor.yellow.rawValue
        self.viewLanguage = try container.decodeIfPresent(String.self, forKey: .viewLanguage)
            ?? container.decodeIfPresent(String.self, forKey: .view_language)
            ?? "en"
        self.isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted)
            ?? container.decodeIfPresent(Bool.self, forKey: .is_deleted)
            ?? false

        let decodedCreatedAt = Self.decodeFlexibleDate(from: container, keys: [.createdAt, .created_at]) ?? Date()
        self.createdAt = decodedCreatedAt
        self.updatedAt = Self.decodeFlexibleDate(from: container, keys: [.updatedAt, .updated_at]) ?? decodedCreatedAt
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: EncodeKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(itemID, forKey: .itemID)
        try container.encode(articleID, forKey: .articleID)
        try container.encode(articleTitle, forKey: .articleTitle)
        try container.encode(sourceDomain, forKey: .sourceDomain)
        try container.encode(locatorID, forKey: .locatorID)
        try container.encodeIfPresent(utf16Start, forKey: .utf16Start)
        let resolvedLength: Int? = {
            if let utf16Length, utf16Length > 0 { return utf16Length }
            if let start = utf16Start, let end = utf16End, start >= 0, end > start {
                return end - start
            }
            return nil
        }()
        try container.encodeIfPresent(resolvedLength, forKey: .utf16Length)
        try container.encode(quotedText, forKey: .quotedText)
        try container.encodeIfPresent(prefixContext, forKey: .prefixContext)
        try container.encodeIfPresent(suffixContext, forKey: .suffixContext)
        try container.encodeIfPresent(trackRaw, forKey: .trackRaw)
        try container.encode(contentVersion, forKey: .contentVersion)
        try container.encode(presentationStyleRaw, forKey: .presentationStyleRaw)
        try container.encode(noteBody, forKey: .noteBody)
        try container.encode(colorRaw, forKey: .colorRaw)
        try container.encode(viewLanguage, forKey: .viewLanguage)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    public func toNotebookHighlightRecord() -> NotebookHighlightRecord {
        let resolvedEnd: Int? = {
            if let start = utf16Start, let end = utf16End, start >= 0, end > start {
                return end
            }
            if let start = utf16Start, let length = utf16Length, start >= 0, length > 0 {
                return start + length
            }
            return nil
        }()
        return NotebookHighlightRecord(
            id: id,
            articleID: articleID,
            locatorID: locatorID,
            quote: quotedText,
            note: noteBody,
            color: HighlightColor(rawValue: colorRaw) ?? .yellow,
            createdAt: createdAt,
            updatedAt: updatedAt,
            utf16Start: resolvedEnd != nil ? utf16Start : nil,
            utf16End: resolvedEnd,
            isDeleted: isDeleted,
            itemID: itemID,
            articleTitle: articleTitle,
            sourceDomain: sourceDomain,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            track: trackRaw.flatMap(HighlightTrack.init(rawValue:)),
            contentVersion: contentVersion,
            presentationStyle: HighlightPresentationStyle(rawValue: presentationStyleRaw) ?? .highlight,
            viewLanguage: viewLanguage
        )
    }

    private static func decodeFlexibleDate(
        from container: KeyedDecodingContainer<DecodeKeys>,
        keys: [DecodeKeys]
    ) -> Date? {
        for key in keys {
            if let date = try? container.decodeIfPresent(Date.self, forKey: key) {
                return date
            }
            if let raw = try? container.decodeIfPresent(String.self, forKey: key) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
                    return parsed
                }
                if let parsed = try? Date.ISO8601FormatStyle().parse(trimmed) {
                    return parsed
                }
            }
        }
        return nil
    }
}

public struct AudioSegmentTimestamp: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(locatorID)_\(startMS)" }
    public let locatorID: String
    public let startMS: Int
    public let endMS: Int

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case startMS = "start_ms"
        case endMS = "end_ms"
    }

    public init(locatorID: String, startMS: Int, endMS: Int) {
        self.locatorID = locatorID
        self.startMS = max(0, startMS)
        self.endMS = max(self.startMS, endMS)
    }

    public func contains(offsetMS: Int) -> Bool {
        offsetMS >= startMS && offsetMS < endMS
    }
}

public struct AudioTrackMetadata: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let articleID: String
    public let contentVersion: Int
    public let translationVersion: Int?
    public let audioMode: AudioLanguageMode
    public let language: String
    public let voiceID: String
    public let providerName: String?
    public let status: AudioTrackStatus
    public let totalSegments: Int
    public let readySegments: Int
    public let totalDurationMS: Int
    public let cacheHit: Bool
    public let timestamps: [AudioSegmentTimestamp]

    enum CodingKeys: String, CodingKey {
        case id
        case articleID = "article_id"
        case contentVersion = "content_version"
        case translationVersion = "translation_version"
        case audioMode = "audio_mode"
        case language
        case voiceID = "voice_id"
        case providerName = "provider_name"
        case status
        case totalSegments = "total_segments"
        case readySegments = "ready_segments"
        case totalDurationMS = "total_duration_ms"
        case cacheHit = "cache_hit"
        case timestamps = "timestamp_cues"
    }

    public init(
        id: String,
        articleID: String,
        contentVersion: Int = 1,
        translationVersion: Int? = nil,
        audioMode: AudioLanguageMode,
        language: String,
        voiceID: String,
        providerName: String? = nil,
        status: AudioTrackStatus = .ready,
        totalSegments: Int = 0,
        readySegments: Int = 0,
        totalDurationMS: Int = 0,
        cacheHit: Bool = false,
        timestamps: [AudioSegmentTimestamp] = []
    ) {
        self.id = id
        self.articleID = articleID
        self.contentVersion = contentVersion
        self.translationVersion = translationVersion
        self.audioMode = audioMode
        self.language = language
        self.voiceID = voiceID
        self.providerName = providerName
        self.status = status
        self.totalSegments = totalSegments
        self.readySegments = readySegments
        self.totalDurationMS = totalDurationMS
        self.cacheHit = cacheHit
        self.timestamps = timestamps
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.articleID = try container.decode(String.self, forKey: .articleID)
        self.contentVersion = try container.decode(Int.self, forKey: .contentVersion)
        self.translationVersion = try container.decodeIfPresent(Int.self, forKey: .translationVersion)
        self.audioMode = try container.decode(AudioLanguageMode.self, forKey: .audioMode)
        self.language = try container.decode(String.self, forKey: .language)
        self.voiceID = try container.decode(String.self, forKey: .voiceID)
        self.providerName = try container.decodeIfPresent(String.self, forKey: .providerName)
        self.status = try container.decode(AudioTrackStatus.self, forKey: .status)
        self.totalSegments = try container.decode(Int.self, forKey: .totalSegments)
        self.readySegments = try container.decode(Int.self, forKey: .readySegments)
        self.totalDurationMS = try container.decode(Int.self, forKey: .totalDurationMS)
        self.cacheHit = try container.decode(Bool.self, forKey: .cacheHit)
        self.timestamps = try container.decodeIfPresent([AudioSegmentTimestamp].self, forKey: .timestamps) ?? []
    }

    /// Resolves the canonical `locatorID` active at the given audio playback offset in milliseconds.
    public func locatorID(atOffsetMS offsetMS: Int) -> String? {
        if let exact = timestamps.first(where: { $0.contains(offsetMS: offsetMS) }) {
            return exact.locatorID
        }
        return timestamps.last(where: { $0.startMS <= offsetMS })?.locatorID
    }

    /// Resolves the audio playback start offset in milliseconds for a canonical `locatorID`.
    public func startMS(forLocatorID locatorID: String) -> Int? {
        timestamps.first(where: { $0.locatorID == locatorID })?.startMS
    }
}

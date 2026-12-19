import AuthenticationServices
import Foundation
import os
import ReaderPodCore
import Security
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Integration DTOs & Errors

public enum IntegrationsError: LocalizedError, Sendable {
    case invalidKindleEmail
    case invalidEndpoint
    case missingCredentials(String)
    case relayUnconfigured(String)
    case readerPodSignInRequired(String)
    case serverError(statusCode: Int, message: String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidKindleEmail:
            return String(localized: "Please enter a valid @kindle.com or @free.kindle.com email address.")
        case .invalidEndpoint:
            return String(localized: "Integration endpoint URL could not be constructed.")
        case .missingCredentials(let detail):
            return detail
        case .relayUnconfigured(let detail):
            return detail
        case .readerPodSignInRequired(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? String(localized: "Sign in to your ReaderPod account to continue.") : trimmed
        case .serverError(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return String(localized: "Integration request failed with HTTP \(statusCode).")
            }
            return trimmed
        case .invalidResponse:
            return String(localized: "Received an unexpected response from the ReaderPod integrations server.")
        }
    }
}

public enum NewsletterAliasStatus: String, Codable, Sendable, Equatable {
    case active
    case rotated
    case disabled
}

public struct NewsletterAliasDTO: Decodable, Sendable, Equatable {
    public let id: String
    public let address: String
    public let status: NewsletterAliasStatus
    public let blockedSenders: [String]
    public let forwardConfirmations: Bool
    public let createdAt: String

    public var isActive: Bool {
        status == .active
    }

    public var isUsableAuthoritativeAddress: Bool {
        isActive && IntegrationsService.isAuthoritativeForwardingAddress(address)
    }

    public init(
        id: String,
        address: String,
        status: NewsletterAliasStatus = .active,
        blockedSenders: [String] = [],
        forwardConfirmations: Bool = true,
        createdAt: String = ""
    ) {
        self.id = id
        self.address = address
        self.status = status
        self.blockedSenders = blockedSenders
        self.forwardConfirmations = forwardConfirmations
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case address
        case aliasEmail = "alias_email"
        case status
        case isActive = "is_active"
        case blockedSenders = "blocked_senders"
        case forwardConfirmations = "forward_confirmations"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawAddress = (try? container.decodeIfPresent(String.self, forKey: .address))
            ?? (try? container.decodeIfPresent(String.self, forKey: .aliasEmail))
            ?? ""
        let trimmedAddress = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedAddress.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .address,
                in: container,
                debugDescription: "Newsletter alias response is missing an email address."
            )
        }
        self.id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? ""
        self.address = trimmedAddress
        if let rawStatus = try? container.decodeIfPresent(String.self, forKey: .status),
           let parsed = NewsletterAliasStatus(
               rawValue: rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
           ) {
            self.status = parsed
        } else if let activeFlag = try? container.decodeIfPresent(Bool.self, forKey: .isActive) {
            self.status = activeFlag ? .active : .disabled
        } else {
            self.status = .active
        }
        self.blockedSenders = (try? container.decodeIfPresent([String].self, forKey: .blockedSenders)) ?? []
        self.forwardConfirmations = (try? container.decodeIfPresent(Bool.self, forKey: .forwardConfirmations)) ?? true
        self.createdAt = (try? container.decodeIfPresent(String.self, forKey: .createdAt)) ?? ""
    }
}

public struct KindleSendResult: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let deliveryID: String
    public let to: String
    public let mode: String
    public let message: String?

    private enum CodingKeys: String, CodingKey {
        case ok
        case deliveryID = "delivery_id"
        case to
        case mode
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? container.decode(Bool.self, forKey: .ok)) ?? true
        self.deliveryID = (try? container.decode(String.self, forKey: .deliveryID)) ?? ""
        self.to = (try? container.decode(String.self, forKey: .to)) ?? ""
        self.mode = (try? container.decode(String.self, forKey: .mode)) ?? "email"
        self.message = try? container.decode(String.self, forKey: .message)
    }
}

public enum GmailConnectionHealth: String, Sendable {
    case disconnected
    case connected
    case sessionExpired
}

public struct GmailSenderDTO: Codable, Identifiable, Sendable, Equatable {
    public let senderEmail: String
    public let senderName: String
    public let domain: String
    public let issueCount: Int
    public let latestSubject: String
    public let latestReceivedAt: String?
    public let hasListHeader: Bool

    public var id: String {
        let normalizedEmail = senderEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedEmail.isEmpty {
            return normalizedEmail
        }
        let normalizedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedDomain.isEmpty {
            return normalizedDomain
        }
        return senderName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public init(
        senderEmail: String,
        senderName: String,
        domain: String,
        issueCount: Int = 1,
        latestSubject: String = "",
        latestReceivedAt: String? = nil,
        hasListHeader: Bool = false
    ) {
        self.senderEmail = senderEmail
        self.senderName = senderName
        self.domain = domain
        self.issueCount = max(1, issueCount)
        self.latestSubject = latestSubject
        self.latestReceivedAt = latestReceivedAt
        self.hasListHeader = hasListHeader
    }

    private enum CodingKeys: String, CodingKey {
        case senderEmail = "sender_email"
        case senderName = "sender_name"
        case domain
        case issueCount = "issue_count"
        case latestSubject = "latest_subject"
        case latestReceivedAt = "latest_received_at"
        case hasListHeader = "has_list_header"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedEmail = (try? container.decodeIfPresent(String.self, forKey: .senderEmail))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.senderEmail = decodedEmail
        let fallbackDomain: String = {
            if let atIndex = decodedEmail.lastIndex(of: "@") {
                return String(decodedEmail[decodedEmail.index(after: atIndex)...]).lowercased()
            }
            return ""
        }()
        let decodedDomain = (try? container.decodeIfPresent(String.self, forKey: .domain))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        self.domain = (decodedDomain?.isEmpty == false) ? (decodedDomain ?? fallbackDomain) : fallbackDomain
        let decodedName = (try? container.decodeIfPresent(String.self, forKey: .senderName))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let decodedName, !decodedName.isEmpty {
            self.senderName = decodedName
        } else if !decodedEmail.isEmpty {
            self.senderName = decodedEmail.split(separator: "@").first.map(String.init) ?? decodedEmail
        } else {
            self.senderName = self.domain.isEmpty ? "Newsletter" : self.domain
        }
        self.issueCount = max(1, (try? container.decodeIfPresent(Int.self, forKey: .issueCount)) ?? 1)
        self.latestSubject = (try? container.decodeIfPresent(String.self, forKey: .latestSubject)) ?? ""
        self.latestReceivedAt = try? container.decodeIfPresent(String.self, forKey: .latestReceivedAt)
        self.hasListHeader = (try? container.decodeIfPresent(Bool.self, forKey: .hasListHeader)) ?? false
    }
}

private struct FlexibleNewsletterBlockDTO: Decodable {
    let locatorID: String?
    let position: Int?
    let blockType: String?
    let level: Int?
    let plainText: String?
    let mediaRef: String?

    private enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case position
        case blockType = "block_type"
        case level
        case plainText = "plain_text"
        case mediaRef = "media_ref"
    }

    func toContentBlock(fallbackPosition: Int) -> ContentBlock? {
        let rawType = (blockType ?? "paragraph").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedType = rawType == "quote" ? "blockquote" : (rawType.isEmpty ? "paragraph" : rawType)
        let text = (plainText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = mediaRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRef = (ref?.isEmpty == false) ? ref : nil

        if normalizedType == "image" {
            guard cleanRef != nil else { return nil }
        } else if normalizedType != "divider" {
            guard !text.isEmpty else { return nil }
        }

        let resolvedPosition = position ?? fallbackPosition
        let rawLocator = locatorID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedLocator = rawLocator.isEmpty
            ? LocatorBuilder.blockLocator(position: resolvedPosition, plainText: text.isEmpty ? (cleanRef ?? normalizedType) : text)
            : rawLocator

        return ContentBlock(
            locatorID: resolvedLocator,
            position: resolvedPosition,
            blockType: normalizedType,
            level: level,
            plainText: text,
            mediaRef: cleanRef
        )
    }
}

public struct GmailNewsletterDTO: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let threadID: String?
    public let title: String
    public let senderName: String
    public let senderEmail: String
    public let listID: String?
    public let receivedAt: String?
    public let snippet: String
    public let htmlContent: String?
    public let plainText: String
    public let blocks: [ContentBlock]?
    public let heroImageURL: String?
    public let wordCount: Int
    public let estimatedReadMinutes: Int
    public let source: String
    public let url: String?

    public var subject: String { title }
    public var sender: String { senderName }
    public var htmlBody: String? { htmlContent }

    public init(
        id: String,
        threadID: String? = nil,
        title: String,
        senderName: String,
        senderEmail: String = "",
        listID: String? = nil,
        receivedAt: String? = nil,
        snippet: String = "",
        htmlContent: String? = nil,
        plainText: String = "",
        blocks: [ContentBlock]? = nil,
        heroImageURL: String? = nil,
        wordCount: Int = 0,
        estimatedReadMinutes: Int = 0,
        source: String = "gmail",
        url: String? = nil
    ) {
        self.id = id
        self.threadID = threadID
        self.title = title
        self.senderName = senderName
        self.senderEmail = senderEmail
        self.listID = listID
        self.receivedAt = receivedAt
        self.snippet = snippet
        self.htmlContent = htmlContent
        self.plainText = plainText
        self.blocks = blocks
        self.heroImageURL = heroImageURL
        self.wordCount = wordCount
        self.estimatedReadMinutes = max(0, estimatedReadMinutes)
        self.source = source
        self.url = url
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case messageID = "message_id"
        case threadID = "thread_id"
        case title
        case subject
        case senderName = "sender_name"
        case sender
        case from
        case senderEmail = "sender_email"
        case listID = "list_id"
        case receivedAt = "received_at"
        case snippet
        case summary
        case htmlContent = "html_content"
        case htmlBody = "html_body"
        case plainText = "plain_text"
        case blocks
        case heroImageURL = "hero_image_url"
        case wordCount = "word_count"
        case estimatedReadMinutes = "estimated_read_minutes"
        case source
        case url
        case canonicalURL = "canonical_url"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decode(String.self, forKey: .id))
            ?? (try? container.decode(String.self, forKey: .messageID))
            ?? UUID().uuidString
        self.threadID = try? container.decodeIfPresent(String.self, forKey: .threadID)
        self.title = (try? container.decode(String.self, forKey: .title))
            ?? (try? container.decode(String.self, forKey: .subject))
            ?? String(localized: "Untitled Newsletter")
        self.senderName = (try? container.decode(String.self, forKey: .senderName))
            ?? (try? container.decode(String.self, forKey: .sender))
            ?? (try? container.decode(String.self, forKey: .from))
            ?? String(localized: "Newsletter")
        self.senderEmail = (try? container.decodeIfPresent(String.self, forKey: .senderEmail)) ?? ""
        self.listID = try? container.decodeIfPresent(String.self, forKey: .listID)
        self.receivedAt = try? container.decodeIfPresent(String.self, forKey: .receivedAt)
        self.snippet = (try? container.decode(String.self, forKey: .snippet))
            ?? (try? container.decode(String.self, forKey: .summary))
            ?? ""
        self.htmlContent = (try? container.decodeIfPresent(String.self, forKey: .htmlContent))
            ?? (try? container.decodeIfPresent(String.self, forKey: .htmlBody))
        let decodedPlain = (try? container.decodeIfPresent(String.self, forKey: .plainText)) ?? ""
        self.plainText = decodedPlain
        if let rawBlocks = try? container.decodeIfPresent([FlexibleNewsletterBlockDTO].self, forKey: .blocks) {
            let mapped = rawBlocks.enumerated().compactMap { index, block in
                block.toContentBlock(fallbackPosition: index)
            }
            self.blocks = mapped.isEmpty ? nil : mapped
        } else {
            self.blocks = nil
        }
        self.heroImageURL = try? container.decodeIfPresent(String.self, forKey: .heroImageURL)
        let fallbackWords = decodedPlain.split(whereSeparator: \.isWhitespace).count
        let decodedWords = (try? container.decodeIfPresent(Int.self, forKey: .wordCount)) ?? fallbackWords
        self.wordCount = max(0, decodedWords)
        let decodedMinutes = (try? container.decodeIfPresent(Int.self, forKey: .estimatedReadMinutes))
            ?? Int(ceil(Double(max(0, decodedWords)) / 220))
        self.estimatedReadMinutes = max(0, decodedMinutes)
        self.source = (try? container.decodeIfPresent(String.self, forKey: .source)) ?? "gmail"
        self.url = (try? container.decodeIfPresent(String.self, forKey: .url))
            ?? (try? container.decodeIfPresent(String.self, forKey: .canonicalURL))
    }
}

public struct NotionArticleSyncPayload: Encodable, Sendable, Equatable {
    public let title: String
    public let url: String
    public let author: String
    public let highlights: [String]
    public let notes: [String]

    public init(
        title: String,
        url: String,
        author: String,
        highlights: [String],
        notes: [String] = []
    ) {
        self.title = title
        self.url = url
        self.author = author
        self.highlights = highlights
        self.notes = notes
    }
}

public struct NotionImportedPage: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let url: String
    public let sourceURL: String?
    public let tags: [String]
    public let summary: String
    public let createdAt: String?
    public let lastEditedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case url
        case sourceURL = "source_url"
        case tags
        case summary
        case createdAt = "created_at"
        case lastEditedAt = "last_edited_at"
    }

    public init(
        id: String,
        title: String,
        url: String,
        sourceURL: String? = nil,
        tags: [String] = [],
        summary: String = "",
        createdAt: String? = nil,
        lastEditedAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.sourceURL = sourceURL
        self.tags = tags
        self.summary = summary
        self.createdAt = createdAt
        self.lastEditedAt = lastEditedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.title = (try? container.decode(String.self, forKey: .title)) ?? String(localized: "Untitled Notion Page")
        self.url = (try? container.decode(String.self, forKey: .url)) ?? ""
        self.sourceURL = try? container.decodeIfPresent(String.self, forKey: .sourceURL)
        self.tags = (try? container.decodeIfPresent([String].self, forKey: .tags)) ?? []
        self.summary = (try? container.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        self.createdAt = try? container.decodeIfPresent(String.self, forKey: .createdAt)
        self.lastEditedAt = try? container.decodeIfPresent(String.self, forKey: .lastEditedAt)
    }
}

public struct NotionImportResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let pages: [NotionImportedPage]
    public let count: Int
    public let hasMore: Bool
    public let nextCursor: String?
    public let message: String?

    private enum CodingKeys: String, CodingKey {
        case ok
        case pages
        case count
        case hasMore = "has_more"
        case nextCursor = "next_cursor"
        case message
    }

    private enum FallbackCodingKeys: String, CodingKey {
        case importedCount = "imported_count"
        case items
    }

    public init(
        ok: Bool = true,
        pages: [NotionImportedPage] = [],
        count: Int? = nil,
        hasMore: Bool = false,
        nextCursor: String? = nil,
        message: String? = nil
    ) {
        self.ok = ok
        self.pages = pages
        self.count = count ?? pages.count
        self.hasMore = hasMore
        self.nextCursor = nextCursor
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = try decoder.container(keyedBy: FallbackCodingKeys.self)
        self.ok = (try? container.decode(Bool.self, forKey: .ok)) ?? true
        let decodedPages = (try? container.decode([NotionImportedPage].self, forKey: .pages))
            ?? (try? fallback.decode([NotionImportedPage].self, forKey: .items))
            ?? []
        self.pages = decodedPages
        self.count = (try? container.decode(Int.self, forKey: .count))
            ?? (try? fallback.decode(Int.self, forKey: .importedCount))
            ?? decodedPages.count
        self.hasMore = (try? container.decode(Bool.self, forKey: .hasMore)) ?? false
        self.nextCursor = try? container.decodeIfPresent(String.self, forKey: .nextCursor)
        self.message = try? container.decodeIfPresent(String.self, forKey: .message)
    }
}

public struct ReadwiseHighlightPayload: Encodable, Sendable, Equatable {
    public let text: String
    public let title: String
    public let author: String?
    public let sourceURL: String?
    public let note: String?
    public let location: String?

    private enum CodingKeys: String, CodingKey {
        case text
        case title
        case author
        case sourceURL = "source_url"
        case note
        case location
    }

    public init(
        text: String,
        title: String,
        author: String? = nil,
        sourceURL: String? = nil,
        note: String? = nil,
        location: String? = nil
    ) {
        self.text = text
        self.title = title
        self.author = author
        if let rawURL = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawURL.isEmpty,
           let parsed = URL(string: rawURL),
           let scheme = parsed.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            self.sourceURL = rawURL
        } else {
            self.sourceURL = nil
        }
        self.note = note
        if let numeric = Self.numericLocation(from: location) {
            self.location = String(numeric)
        } else {
            self.location = nil
        }
    }

    /// Extracts a Readwise v2-compatible non-negative integer location from locator IDs
    /// such as `"blk_v1_0012_a1b2c3d4"`, `"p-3"`, `"Location 42"`, or `"12"`.
    public static func numericLocation(from rawLocation: String?, fallbackIndex: Int? = nil) -> Int? {
        if let rawLocation {
            let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let direct = Int(trimmed), direct >= 0 {
                    return direct
                }
                if let match = trimmed.firstMatch(of: #/(?:blk|trn)_v\d+_(\d+)/#.ignoresCase()),
                   let parsed = Int(match.output.1),
                   parsed >= 0 {
                    return parsed
                }
                if let match = trimmed.firstMatch(of: #/(\d+)/#),
                   let parsed = Int(match.output.1),
                   parsed >= 0 {
                    return parsed
                }
            }
        }
        if let fallbackIndex, fallbackIndex >= 0 {
            return fallbackIndex
        }
        return nil
    }

    /// Returns a numeric string suitable for `ReadwiseHighlightPayload.location` (e.g. `"12"`).
    public static func numericLocationString(from rawLocation: String?, fallbackIndex: Int? = nil) -> String? {
        numericLocation(from: rawLocation, fallbackIndex: fallbackIndex).map(String.init)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(author, forKey: .author)
        try container.encodeIfPresent(sourceURL, forKey: .sourceURL)
        try container.encodeIfPresent(note, forKey: .note)
        if let numericLocation = Self.numericLocation(from: location) {
            try container.encode(numericLocation, forKey: .location)
        }
    }
}

public struct IntegrationSyncResult: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let syncedCount: Int
    public let remoteID: String?
    public let message: String?

    private enum CodingKeys: String, CodingKey {
        case ok
        case syncedCount = "synced_count"
        case count
        case pageID = "page_id"
        case remoteID = "remote_id"
        case id
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? container.decode(Bool.self, forKey: .ok)) ?? true
        self.syncedCount = (try? container.decode(Int.self, forKey: .syncedCount))
            ?? (try? container.decode(Int.self, forKey: .count))
            ?? 1
        self.remoteID = (try? container.decode(String.self, forKey: .pageID))
            ?? (try? container.decode(String.self, forKey: .remoteID))
            ?? (try? container.decode(String.self, forKey: .id))
        self.message = try? container.decode(String.self, forKey: .message)
    }

    public init(
        ok: Bool = true,
        syncedCount: Int = 1,
        remoteID: String? = nil,
        message: String? = nil
    ) {
        self.ok = ok
        self.syncedCount = syncedCount
        self.remoteID = remoteID
        self.message = message
    }
}

public struct PersonalAPITokenDTO: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let prefix: String
    public let createdAt: String
    public let lastUsedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case label
        case prefix
        case tokenPrefix = "token_prefix"
        case createdAt = "created_at"
        case lastUsedAt = "last_used_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.name = (try? container.decode(String.self, forKey: .name))
            ?? (try? container.decode(String.self, forKey: .label))
            ?? String(localized: "API Token")
        self.prefix = (try? container.decode(String.self, forKey: .prefix))
            ?? (try? container.decode(String.self, forKey: .tokenPrefix))
            ?? "rp_live_"
        self.createdAt = (try? container.decode(String.self, forKey: .createdAt)) ?? ""
        self.lastUsedAt = try? container.decode(String.self, forKey: .lastUsedAt)
    }
}

public struct CreatedAPITokenDTO: Decodable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let token: String
    public let prefix: String
    public let createdAt: String

    private struct NestedTokenMetadata: Decodable {
        let id: String?
        let name: String?
        let label: String?
        let prefix: String?
        let tokenPrefix: String?
        let createdAt: String?

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case label
            case prefix
            case tokenPrefix = "token_prefix"
            case createdAt = "created_at"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case label
        case record
        case token
        case secret
        case accessToken = "access_token"
        case prefix
        case tokenPrefix = "token_prefix"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let nestedRecord = try? container.decode(NestedTokenMetadata.self, forKey: .record)
        let nestedToken = try? container.decode(NestedTokenMetadata.self, forKey: .token)
        let tokenString = try? container.decode(String.self, forKey: .token)

        func firstNonEmpty(_ candidates: [String?]) -> String? {
            for candidate in candidates {
                if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trimmed.isEmpty {
                    return trimmed
                }
            }
            return nil
        }

        let secret = firstNonEmpty([
            try? container.decodeIfPresent(String.self, forKey: .secret),
            tokenString,
            try? container.decodeIfPresent(String.self, forKey: .accessToken)
        ]) ?? ""

        self.id = firstNonEmpty([
            nestedRecord?.id,
            nestedToken?.id,
            try? container.decodeIfPresent(String.self, forKey: .id)
        ]) ?? UUID().uuidString

        self.name = firstNonEmpty([
            nestedRecord?.name,
            nestedRecord?.label,
            nestedToken?.name,
            nestedToken?.label,
            try? container.decodeIfPresent(String.self, forKey: .name),
            try? container.decodeIfPresent(String.self, forKey: .label)
        ]) ?? String(localized: "API Token")

        self.token = secret

        self.prefix = firstNonEmpty([
            nestedRecord?.prefix,
            nestedRecord?.tokenPrefix,
            nestedToken?.prefix,
            nestedToken?.tokenPrefix,
            try? container.decodeIfPresent(String.self, forKey: .prefix),
            try? container.decodeIfPresent(String.self, forKey: .tokenPrefix)
        ]) ?? String(secret.prefix(16))

        self.createdAt = firstNonEmpty([
            nestedRecord?.createdAt,
            nestedToken?.createdAt,
            try? container.decodeIfPresent(String.self, forKey: .createdAt)
        ]) ?? ""
    }
}

// MARK: - Keychain Credential Store (Zero Secrets in UserDefaults)

public enum IntegrationCredentialKey: String, Sendable {
    case notionAPIKey = "readerpod.integration.notion.apiKey"
    case notionDatabaseID = "readerpod.integration.notion.databaseID"
    case readwiseToken = "readerpod.integration.readwise.token"
    case gmailAccessToken = "readerpod.integration.gmail.accessToken"
    case gmailRefreshToken = "readerpod.integration.gmail.refreshToken"
    case gmailAccountEmail = "readerpod.integration.gmail.accountEmail"
    case gmailTokenExpiresAt = "readerpod.integration.gmail.expiresAt"
}

public enum IntegrationCredentialStore {
    private static let serviceName = "app.readerpod.integrations"

    public static func load(_ key: IntegrationCredentialKey) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else {
            return nil
        }
        return value
    }

    public static func save(_ value: String, for key: IntegrationCredentialKey) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            delete(key)
            return
        }
        delete(key)
        guard let data = trimmed.data(using: .utf8) else { return }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key.rawValue,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(attributes as CFDictionary, nil)
    }

    public static func delete(_ key: IntegrationCredentialKey) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key.rawValue
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func hasCredential(_ key: IntegrationCredentialKey) -> Bool {
        load(key) != nil
    }
}

// MARK: - Kindle Validation & HTML Export Helpers

public enum KindleEmailValidator {
    public static func isValidKindleEmail(_ raw: String) -> Bool {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty, !clean.contains(" ") else { return false }
        let parts = clean.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let domain = String(parts[1])
        return domain == "kindle.com" || domain == "free.kindle.com"
    }
}

public enum KindleHTMLFormatter {
    public static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    public static func buildHTML(
        title: String,
        author: String?,
        url: String,
        paragraphs: [String]
    ) -> String {
        let authorMarkup: String
        if let author, !author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            authorMarkup = "<p class=\"meta\">By \(escapeHTML(author))</p>"
        } else {
            authorMarkup = ""
        }
        let urlMarkup = url.isEmpty
            ? ""
            : "<p class=\"meta\"><a href=\"\(escapeHTML(url))\">\(escapeHTML(url))</a></p>"
        let bodyMarkup = paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { "<p>\(escapeHTML($0))</p>" }
            .joined(separator: "\n")

        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <title>\(escapeHTML(title))</title>
        <style>body{font-family:Georgia,serif;line-height:1.6;margin:1.5em;}h1{font-size:1.4em;}.meta{color:#555;font-size:0.9em;}</style>
        </head>
        <body>
        <article>
        <h1>\(escapeHTML(title))</h1>
        \(authorMarkup)
        \(urlMarkup)
        \(bodyMarkup)
        </article>
        </body>
        </html>
        """
    }

    public static func writeTemporaryHTMLFile(
        title: String,
        htmlContent: String
    ) throws -> URL {
        let slug = title
            .lowercased()
            .replacing(/[^a-z0-9]+/, with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let filename = "\(slug.isEmpty ? "readerpod-article" : String(slug.prefix(48))).html"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try htmlContent.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }
}

// MARK: - Structured Markdown Exporter (Obsidian / Roam / Logseq)

public enum MarkdownExportDialect: String, CaseIterable, Identifiable, Sendable {
    case obsidian = "Obsidian"
    case roam = "Roam Research"
    case logseq = "Logseq"

    public var id: String { rawValue }

    public var fileSuffix: String {
        switch self {
        case .obsidian: return "obsidian"
        case .roam: return "roam"
        case .logseq: return "logseq"
        }
    }
}

public enum IntegrationMarkdownExporter {
    public static func render(
        dialect: MarkdownExportDialect,
        items: [LibraryItemViewModel],
        annotations: [ReaderAnnotation]
    ) -> String {
        let exportedISO = Date.now.formatted(.iso8601)
        let annotationsByArticle = Dictionary(grouping: annotations, by: \.articleID)
        let itemsByArticleID = Dictionary(items.map { ($0.articleID, $0) }, uniquingKeysWith: { first, _ in first })

        switch dialect {
        case .obsidian:
            return renderObsidian(
                exportedISO: exportedISO,
                itemsByArticleID: itemsByArticleID,
                annotationsByArticle: annotationsByArticle,
                fallbackItems: items
            )
        case .roam:
            return renderRoam(
                exportedISO: exportedISO,
                itemsByArticleID: itemsByArticleID,
                annotationsByArticle: annotationsByArticle,
                fallbackItems: items
            )
        case .logseq:
            return renderLogseq(
                exportedISO: exportedISO,
                itemsByArticleID: itemsByArticleID,
                annotationsByArticle: annotationsByArticle,
                fallbackItems: items
            )
        }
    }

    public static func writeTemporaryMarkdownFile(
        dialect: MarkdownExportDialect,
        markdown: String
    ) throws -> URL {
        let filename = "readerpod-highlights-\(dialect.fileSuffix).md"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    private static func renderObsidian(
        exportedISO: String,
        itemsByArticleID: [String: LibraryItemViewModel],
        annotationsByArticle: [String: [ReaderAnnotation]],
        fallbackItems: [LibraryItemViewModel]
    ) -> String {
        let allTags = Array(Set(fallbackItems.flatMap(\.tags))).sorted()
        let tagYAML = allTags.isEmpty
            ? "  - readerpod\n  - highlights"
            : (["readerpod", "highlights"] + allTags).map { "  - \($0)" }.joined(separator: "\n")

        var lines: [String] = [
            "---",
            "source: ReaderPod",
            "exported_at: \"\(exportedISO)\"",
            "highlight_count: \(annotationsByArticle.values.reduce(0) { $0 + $1.count })",
            "tags:",
            tagYAML,
            "---",
            "",
            "# ReaderPod Highlights",
            ""
        ]

        if annotationsByArticle.isEmpty {
            lines.append("## Saved Articles")
            lines.append("")
            for item in fallbackItems.prefix(50) {
                let author = item.authors.isEmpty ? "" : " — \(item.authors.joined(separator: ", "))"
                lines.append("- [\(item.title)](\(item.canonicalURL))\(author)")
            }
            return lines.joined(separator: "\n")
        }

        for (articleID, group) in annotationsByArticle.sorted(by: { $0.key < $1.key }) {
            let item = itemsByArticleID[articleID]
            let title = item?.title ?? group.first?.articleTitle ?? "Untitled"
            let url = item?.canonicalURL ?? ""
            let author = item?.authors.joined(separator: ", ") ?? ""

            lines.append("## \(title)")
            if !author.isEmpty { lines.append("- **Author:** \(author)") }
            if !url.isEmpty { lines.append("- **Source:** [\(url)](\(url))") }
            if let tags = item?.tags, !tags.isEmpty {
                lines.append("- **Tags:** \(tags.map { "#\($0)" }.joined(separator: " "))")
            }
            lines.append("")
            for ann in group {
                lines.append("> \(ann.quotedText)")
                if !ann.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append(">")
                    lines.append("> **Note:** \(ann.noteBody)")
                }
                lines.append("")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func renderRoam(
        exportedISO: String,
        itemsByArticleID: [String: LibraryItemViewModel],
        annotationsByArticle: [String: [ReaderAnnotation]],
        fallbackItems: [LibraryItemViewModel]
    ) -> String {
        var lines: [String] = [
            "- #[[ReaderPod Highlights]]",
            "    - Exported:: \(exportedISO)"
        ]
        if annotationsByArticle.isEmpty {
            for item in fallbackItems.prefix(50) {
                lines.append("    - [[\(item.title)]] ([source](\(item.canonicalURL)))")
            }
            return lines.joined(separator: "\n")
        }
        for (articleID, group) in annotationsByArticle.sorted(by: { $0.key < $1.key }) {
            let item = itemsByArticleID[articleID]
            let title = item?.title ?? group.first?.articleTitle ?? "Untitled"
            let url = item?.canonicalURL ?? ""
            lines.append("    - [[\(title)]]")
            if !url.isEmpty {
                lines.append("        - URL:: \(url)")
            }
            for ann in group {
                lines.append("        - > \(ann.quotedText)")
                if !ann.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("            - Note:: \(ann.noteBody)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func renderLogseq(
        exportedISO: String,
        itemsByArticleID: [String: LibraryItemViewModel],
        annotationsByArticle: [String: [ReaderAnnotation]],
        fallbackItems: [LibraryItemViewModel]
    ) -> String {
        var lines: [String] = [
            "title:: ReaderPod Highlights",
            "exported-at:: \(exportedISO)",
            "tags:: [[ReaderPod]], [[Highlights]]",
            ""
        ]
        if annotationsByArticle.isEmpty {
            for item in fallbackItems.prefix(50) {
                lines.append("- [\(item.title)](\(item.canonicalURL))")
            }
            return lines.joined(separator: "\n")
        }
        for (articleID, group) in annotationsByArticle.sorted(by: { $0.key < $1.key }) {
            let item = itemsByArticleID[articleID]
            let title = item?.title ?? group.first?.articleTitle ?? "Untitled"
            let url = item?.canonicalURL ?? ""
            lines.append("- ## \(title)")
            if !url.isEmpty {
                lines.append("  url:: \(url)")
            }
            for ann in group {
                lines.append("  - > \(ann.quotedText)")
                if !ann.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("    - \(ann.noteBody)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Gmail OAuth Callback Parser & ASWebAuthenticationSession Coordinator

public struct GmailOAuthTokenPayload: Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String?
    public let expiresIn: TimeInterval?
    public let accountEmail: String?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresIn: TimeInterval? = nil,
        accountEmail: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresIn = expiresIn
        self.accountEmail = accountEmail
    }
}

public enum GmailOAuthCallbackResult: Equatable, Sendable {
    case token(String)
    case error(String)
    case missingToken
}

public enum GmailOAuthCallbackParser {
    /// Parses `readerpod://oauth/gmail?access_token=...` (or `?error=...` / `#access_token=...`).
    public static func parse(_ callbackURL: URL) -> GmailOAuthCallbackResult {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            return .missingToken
        }
        if let result = parseQueryItems(components.queryItems ?? []) {
            return result
        }
        if let fragment = components.fragment, !fragment.isEmpty {
            var fragmentComponents = URLComponents()
            fragmentComponents.query = fragment
            if let result = parseQueryItems(fragmentComponents.queryItems ?? []) {
                return result
            }
        }
        return .missingToken
    }

    /// Extracts full OAuth token bundle (`access_token`, `refresh_token`, `expires_in`, `email`) from callback URL.
    public static func parseTokenPayload(_ callbackURL: URL) -> GmailOAuthTokenPayload? {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let allItems: [URLQueryItem] = {
            var items = components.queryItems ?? []
            if let fragment = components.fragment, !fragment.isEmpty {
                var fragmentComponents = URLComponents()
                fragmentComponents.query = fragment
                items.append(contentsOf: fragmentComponents.queryItems ?? [])
            }
            return items
        }()
        guard let accessToken = allItems.first(where: { $0.name == "access_token" || $0.name == "code" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !accessToken.isEmpty
        else {
            return nil
        }
        let refreshToken = allItems.first(where: { $0.name == "refresh_token" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let expiresIn = allItems.first(where: { $0.name == "expires_in" })?.value
            .flatMap { TimeInterval($0) }
        let email = allItems.first(where: { $0.name == "email" || $0.name == "gmail_address" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return GmailOAuthTokenPayload(
            accessToken: accessToken,
            refreshToken: (refreshToken?.isEmpty == false) ? refreshToken : nil,
            expiresIn: expiresIn,
            accountEmail: (email?.isEmpty == false) ? email : nil
        )
    }

    private static func parseQueryItems(_ items: [URLQueryItem]) -> GmailOAuthCallbackResult? {
        if let errorParam = items.first(where: { $0.name == "error" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !errorParam.isEmpty {
            let description = items.first(where: { $0.name == "error_description" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let description, !description.isEmpty {
                return .error(description)
            }
            return .error(errorParam)
        }
        if let token = items.first(where: { $0.name == "access_token" || $0.name == "code" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return .token(token)
        }
        return nil
    }
}

@MainActor
public final class GmailOAuthSessionCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var activeSession: ASWebAuthenticationSession?

    public func startOAuth(url: URL, callbackScheme: String = "readerpod") async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: callbackScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor in
                    self?.activeSession = nil
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let callbackURL {
                        continuation.resume(returning: callbackURL)
                    } else {
                        continuation.resume(throwing: IntegrationsError.invalidResponse)
                    }
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session
            if !session.start() {
                self.activeSession = nil
                continuation.resume(throwing: IntegrationsError.invalidEndpoint)
            }
        }
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return keyWindow
        }
        if let firstWindow = scenes.flatMap(\.windows).first {
            return firstWindow
        }
        #endif
        return ASPresentationAnchor()
    }
}

// MARK: - IntegrationsService Actor (ResilientHTTPClient.shared)

public actor IntegrationsService {
    public static let shared = IntegrationsService()

    private let httpClient: ResilientHTTPClient
    private let logger = Logger(subsystem: "app.readerpod.ios", category: "IntegrationsService")

    public init(httpClient: ResilientHTTPClient = .shared) {
        self.httpClient = httpClient
    }

    // MARK: - Kindle

    public func sendToKindle(
        email: String,
        title: String,
        author: String?,
        url: String,
        htmlContent: String
    ) async throws -> KindleSendResult {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KindleEmailValidator.isValidKindleEmail(cleanEmail) else {
            throw IntegrationsError.invalidKindleEmail
        }

        struct RequestBody: Encodable {
            let email: String
            let title: String
            let author: String
            let url: String
            let htmlContent: String

            enum CodingKeys: String, CodingKey {
                case email
                case title
                case author
                case url
                case htmlContent = "html_content"
            }
        }

        let body = RequestBody(
            email: cleanEmail,
            title: title,
            author: author ?? "",
            url: url,
            htmlContent: htmlContent
        )
        let request = try await makeJSONRequest(path: "integrations/kindle/send", method: "POST", body: body)
        let (data, statusCode) = try await execute(request)

        if statusCode == 501 || statusCode == 503 {
            let msg = parseServerMessage(from: data) ?? String(localized: "Cloud Kindle relay is not configured yet.")
            throw IntegrationsError.relayUnconfigured(msg)
        }
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to deliver article to Kindle.")
            )
        }
        Self.setKindleVerified(true)
        return try JSONDecoder().decode(KindleSendResult.self, from: data)
    }

    // MARK: - Gmail

    private struct GmailConnectResponse: Decodable {
        let url: String?
        let authURL: String?
        let connectURL: String?

        enum CodingKeys: String, CodingKey {
            case url
            case authURL = "auth_url"
            case connectURL = "connect_url"
        }

        var resolvedURLString: String? {
            url ?? authURL ?? connectURL
        }
    }

    public func fetchGmailConnectURL() async throws -> URL? {
        #if READERPOD_DEV
        // The current Gmail gateway always uses the App Store build’s callback.
        // Do not initiate a flow that could hand Dev data to that bundle.
        return nil
        #else
        let request = try await makeRequest(path: "integrations/gmail/connect", method: "GET")
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to fetch Gmail connect URL.")
            )
        }
        let decoded = try JSONDecoder().decode(GmailConnectResponse.self, from: data)
        guard let raw = decoded.resolvedURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        return URL(string: raw)
        #endif
    }

    private struct GmailSendersResponse: Decodable {
        let senders: [GmailSenderDTO]?
        let refreshedAccessToken: String?
        let expiresIn: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case senders
            case refreshedAccessToken = "refreshed_access_token"
            case expiresIn = "expires_in"
        }
    }

    private struct GmailSyncResponse: Decodable {
        let newsletters: [GmailNewsletterDTO]?
        let items: [GmailNewsletterDTO]?
        let refreshedAccessToken: String?
        let expiresIn: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case newsletters
            case items
            case refreshedAccessToken = "refreshed_access_token"
            case expiresIn = "expires_in"
        }
    }

    private struct ForwardingInboxResponse: Decodable {
        let items: [GmailNewsletterDTO]?
        let newsletters: [GmailNewsletterDTO]?
    }

    private func persistRefreshedGmailTokenIfPresent(
        refreshedAccessToken: String?,
        expiresIn: TimeInterval?
    ) {
        guard let token = refreshedAccessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return
        }
        IntegrationCredentialStore.save(token, for: .gmailAccessToken)
        if let expiresIn, expiresIn > 0 {
            let expiresAt = Date().addingTimeInterval(expiresIn).timeIntervalSince1970
            IntegrationCredentialStore.save(String(Int(expiresAt)), for: .gmailTokenExpiresAt)
        }
    }

    /// Scans recent Gmail newsletter headers (`POST /v1/integrations/gmail/senders`) and returns
    /// deduplicated senders sorted alphabetically. Automatically persists any refreshed access token.
    public func discoverGmailSenders(
        accessToken: String,
        refreshToken: String? = nil
    ) async throws -> [GmailSenderDTO] {
        let cleanToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateRefresh = (refreshToken ?? IntegrationCredentialStore.load(.gmailRefreshToken))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRefresh = (candidateRefresh?.isEmpty == false) ? candidateRefresh : nil
        guard !cleanToken.isEmpty || resolvedRefresh != nil else {
            throw IntegrationsError.missingCredentials(String(localized: "Connect Gmail first to scan newsletter senders."))
        }

        struct RequestBody: Encodable {
            let accessToken: String
            let refreshToken: String?

            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case refreshToken = "refresh_token"
            }
        }

        var request = try await makeJSONRequest(
            path: "integrations/gmail/senders",
            method: "POST",
            body: RequestBody(accessToken: cleanToken, refreshToken: resolvedRefresh)
        )
        request.timeoutInterval = 30
        let (data, http) = try await executeWithResponse(request)
        let statusCode = http.statusCode
        guard (200...299).contains(statusCode) else {
            if isReaderPodSessionAuthFailure(statusCode: statusCode, data: data, response: http) {
                throw IntegrationsError.readerPodSignInRequired(
                    String(localized: "Sign in to your ReaderPod account to scan Gmail newsletter senders.")
                )
            }
            if statusCode == 401 {
                Self.setGmailSessionExpired(true)
            }
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to scan Gmail newsletter senders.")
            )
        }
        if UserDefaults.standard.bool(forKey: Self.gmailSessionExpiredKey) {
            Self.setGmailSessionExpired(false)
        }
        let decoded = try JSONDecoder().decode(GmailSendersResponse.self, from: data)
        persistRefreshedGmailTokenIfPresent(
            refreshedAccessToken: decoded.refreshedAccessToken,
            expiresIn: decoded.expiresIn
        )
        return (decoded.senders ?? []).sorted {
            $0.senderName.localizedCaseInsensitiveCompare($1.senderName) == .orderedAscending
        }
    }

    /// Syncs newsletters from Gmail (`POST /v1/integrations/gmail/sync`), optionally scoped to
    /// explicitly followed senders and supporting automatic Edge OAuth token refresh.
    public func syncGmailNewsletters(
        accessToken: String,
        refreshToken: String? = nil,
        followedSenders: [String]? = nil,
        maxResults: Int = 20
    ) async throws -> [GmailNewsletterDTO] {
        let cleanToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateRefresh = (refreshToken ?? IntegrationCredentialStore.load(.gmailRefreshToken))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRefresh = (candidateRefresh?.isEmpty == false) ? candidateRefresh : nil
        guard !cleanToken.isEmpty || resolvedRefresh != nil else {
            throw IntegrationsError.missingCredentials(String(localized: "Connect Gmail first to sync newsletters."))
        }

        let normalizedFollowed: [String]? = {
            guard let followedSenders else { return nil }
            let cleaned = followedSenders
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            return cleaned.isEmpty ? nil : cleaned
        }()

        struct RequestBody: Encodable {
            let accessToken: String
            let refreshToken: String?
            let followedSenders: [String]?
            let maxResults: Int

            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case refreshToken = "refresh_token"
                case followedSenders = "followed_senders"
                case maxResults = "max_results"
            }
        }

        let clampedMax = max(1, min(maxResults, 30))
        var request = try await makeJSONRequest(
            path: "integrations/gmail/sync",
            method: "POST",
            body: RequestBody(
                accessToken: cleanToken,
                refreshToken: resolvedRefresh,
                followedSenders: normalizedFollowed,
                maxResults: clampedMax
            )
        )
        request.timeoutInterval = 30
        let (data, http) = try await executeWithResponse(request)
        let statusCode = http.statusCode
        guard (200...299).contains(statusCode) else {
            if isReaderPodSessionAuthFailure(statusCode: statusCode, data: data, response: http) {
                throw IntegrationsError.readerPodSignInRequired(
                    String(localized: "Sign in to your ReaderPod account to sync Gmail newsletters.")
                )
            }
            if statusCode == 401 {
                Self.setGmailSessionExpired(true)
            }
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to sync Gmail newsletters.")
            )
        }
        if UserDefaults.standard.bool(forKey: Self.gmailSessionExpiredKey) {
            Self.setGmailSessionExpired(false)
        }
        let decoded = try JSONDecoder().decode(GmailSyncResponse.self, from: data)
        persistRefreshedGmailTokenIfPresent(
            refreshedAccessToken: decoded.refreshedAccessToken,
            expiresIn: decoded.expiresIn
        )
        return decoded.items ?? decoded.newsletters ?? []
    }

    // MARK: - Server-Provisioned Newsletter Forwarding Alias

    /// Validates and normalizes an authoritative server-provisioned ReaderPod forwarding address
    /// (`rp-<token>@<domain>`). Rejects legacy unprovisioned local `reader-*` addresses.
    public static func normalizedAuthoritativeForwardingAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasPrefix("<"), candidate.hasSuffix(">"), candidate.count > 2 {
            candidate = String(candidate.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lowered = candidate.lowercased()
        guard !lowered.isEmpty, lowered.count <= 254 else { return nil }
        let parts = lowered.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let localRaw = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let domain = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !domain.isEmpty,
              domain.contains("."),
              !domain.contains("/"),
              !domain.contains("\\"),
              !domain.contains(where: \.isWhitespace) else {
            return nil
        }
        let localPart = localRaw.split(separator: "+", maxSplits: 1).first.map(String.init) ?? localRaw
        let authoritativeRegex = #/^rp-[a-z0-9][a-z0-9_-]{1,60}$/#
        guard localPart.wholeMatch(of: authoritativeRegex) != nil else {
            return nil
        }
        return "\(localRaw)@\(domain)"
    }

    /// Returns `true` only for server-provisioned `rp-*@<domain>` addresses.
    public static func isAuthoritativeForwardingAddress(_ raw: String?) -> Bool {
        normalizedAuthoritativeForwardingAddress(raw) != nil
    }

    /// Fetches (or provisions on first call) the signed-in user's authoritative
    /// `@mail.getreaderpod.app` forwarding alias (`GET /v1/extended/newsletters/alias`).
    public func fetchNewsletterAlias() async throws -> NewsletterAliasDTO {
        let request = try await makeAuthenticatedProductRequest(
            path: "extended/newsletters/alias",
            method: "GET",
            signInMessage: String(localized: "Sign in to your ReaderPod account to get your personal forwarding email address.")
        )
        let (data, http) = try await executeWithResponse(request)
        let statusCode = http.statusCode
        if statusCode == 401 {
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to get your personal forwarding email address.")
            )
        }
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to load your ReaderPod forwarding address.")
            )
        }
        let decoded = try JSONDecoder().decode(NewsletterAliasDTO.self, from: data)
        guard Self.isAuthoritativeForwardingAddress(decoded.address) else {
            throw IntegrationsError.invalidResponse
        }
        return decoded
    }

    /// Rotates the signed-in user's authoritative `@mail.getreaderpod.app` forwarding alias
    /// (`POST /v1/extended/newsletters/alias`), returning the newly minted active `rp-*` address.
    public func rotateNewsletterAlias() async throws -> NewsletterAliasDTO {
        var request = try await makeAuthenticatedProductRequest(
            path: "extended/newsletters/alias",
            method: "POST",
            signInMessage: String(localized: "Sign in to your ReaderPod account to rotate your forwarding email address.")
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, http) = try await executeWithResponse(request)
        let statusCode = http.statusCode
        if statusCode == 401 {
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to rotate your forwarding email address.")
            )
        }
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to rotate your ReaderPod forwarding address.")
            )
        }
        let decoded = try JSONDecoder().decode(NewsletterAliasDTO.self, from: data)
        guard Self.isAuthoritativeForwardingAddress(decoded.address) else {
            throw IntegrationsError.invalidResponse
        }
        return decoded
    }

    /// Extracts the normalized authoritative inbox token (`rp-*`) from a ReaderPod forwarding address
    /// (e.g. `rp-a7f2b91c0e@mail.getreaderpod.app` -> `rp-a7f2b91c0e`).
    /// Rejects legacy unprovisioned `reader-*` addresses by returning `""`.
    public static func extractForwardingToken(from forwardingAddress: String) -> String {
        var candidate = forwardingAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasPrefix("<"), candidate.hasSuffix(">"), candidate.count > 2 {
            candidate = String(candidate.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lowered = candidate.lowercased()
        let localRaw = lowered.split(separator: "@", maxSplits: 1).first.map(String.init) ?? lowered
        let localPart = localRaw.split(separator: "+", maxSplits: 1).first.map(String.init) ?? localRaw
        let authoritativeRegex = #/^rp-[a-z0-9][a-z0-9_-]{1,60}$/#
        guard localPart.wholeMatch(of: authoritativeRegex) != nil else {
            return ""
        }
        return localPart
    }

    /// Fetches forwarded newsletters received at the user's authoritative ReaderPod email address
    /// (`GET /v1/integrations/forwarding/inbox`). When `forwardingAddress` is empty or legacy,
    /// omits `token` so the server resolves the signed-in owner's active `rp-*` alias directly.
    public func fetchForwardedNewsletters(forwardingAddress: String = "") async throws -> [GmailNewsletterDTO] {
        guard let bearerToken = await resolveClerkBearerToken() else {
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to check forwarded newsletters.")
            )
        }

        let token = Self.extractForwardingToken(from: forwardingAddress)
        let baseURL = try endpointURL(path: "integrations/forwarding/inbox")
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw IntegrationsError.invalidEndpoint
        }
        if !token.isEmpty {
            components.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        guard let url = components.url else {
            throw IntegrationsError.invalidEndpoint
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let userID = await MainActor.run(body: { LiveServicesManager.currentUserID }), !userID.isEmpty {
            request.setValue(userID, forHTTPHeaderField: "X-ReaderPod-User-Id")
        }
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let (data, http) = try await executeWithResponse(request)
        let statusCode = http.statusCode
        if statusCode == 401 {
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to check forwarded newsletters.")
            )
        }
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to check forwarded newsletters.")
            )
        }
        let decoded = try JSONDecoder().decode(ForwardingInboxResponse.self, from: data)
        return decoded.items ?? decoded.newsletters ?? []
    }

    private static let gmailSessionExpiredKey = "readerpod.gmail.sessionExpired"
    private static let notionAuthInvalidKey = "readerpod.notion.authInvalid"
    private static let readwiseAuthInvalidKey = "readerpod.readwise.authInvalid"
    private static let kindleVerifiedKey = "readerpod.kindle.deliveryVerified"

    /// Returns `true` when either a Gmail access token or refresh token is stored in Keychain.
    public static func hasGmailCredentials() -> Bool {
        IntegrationCredentialStore.hasCredential(.gmailAccessToken)
            || IntegrationCredentialStore.hasCredential(.gmailRefreshToken)
    }

    /// Actor-isolated because the credential reads are synchronous Security calls.
    func gmailConnectionSnapshot() -> (health: GmailConnectionHealth, email: String?) {
        let health = Self.gmailConnectionHealth
        return (health, health == .disconnected ? nil : IntegrationCredentialStore.load(.gmailAccountEmail))
    }

    public static var gmailConnectionHealth: GmailConnectionHealth {
        guard hasGmailCredentials() else { return .disconnected }
        if UserDefaults.standard.bool(forKey: gmailSessionExpiredKey) {
            return .sessionExpired
        }
        return .connected
    }

    public static func setGmailSessionExpired(_ expired: Bool) {
        UserDefaults.standard.set(expired, forKey: gmailSessionExpiredKey)
        if Thread.isMainThread {
            NotificationCenter.default.post(
                name: Notification.Name("app.readerpod.gmailAuthDidChange"),
                object: nil
            )
        } else {
            Task { @MainActor in
                NotificationCenter.default.post(
                    name: Notification.Name("app.readerpod.gmailAuthDidChange"),
                    object: nil
                )
            }
        }
    }

    public static var isNotionAuthInvalid: Bool {
        UserDefaults.standard.bool(forKey: notionAuthInvalidKey)
    }

    public static func setNotionAuthInvalid(_ invalid: Bool) {
        UserDefaults.standard.set(invalid, forKey: notionAuthInvalidKey)
    }

    public static var isReadwiseAuthInvalid: Bool {
        UserDefaults.standard.bool(forKey: readwiseAuthInvalidKey)
    }

    public static func setReadwiseAuthInvalid(_ invalid: Bool) {
        UserDefaults.standard.set(invalid, forKey: readwiseAuthInvalidKey)
    }

    public static var isKindleVerified: Bool {
        UserDefaults.standard.bool(forKey: kindleVerifiedKey)
    }

    public static func setKindleVerified(_ verified: Bool) {
        UserDefaults.standard.set(verified, forKey: kindleVerifiedKey)
    }

    /// Fetches the connected Gmail email address via Google Gmail Profile API (`gmail.readonly` scope).
    public func fetchGmailAccountEmail(accessToken: String) async -> String? {
        let cleanToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty,
              let url = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/profile")
        else {
            return nil
        }

        struct GmailProfileResponse: Decodable {
            let emailAddress: String?
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10

        guard let (data, statusCode) = try? await execute(request) else {
            return nil
        }
        if statusCode == 401 {
            if IntegrationCredentialStore.load(.gmailRefreshToken)?.isEmpty != false {
                Self.setGmailSessionExpired(true)
            }
            return nil
        }
        guard (200...299).contains(statusCode),
              let decoded = try? JSONDecoder().decode(GmailProfileResponse.self, from: data),
              let email = decoded.emailAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty
        else {
            return nil
        }
        return email
    }

    /// Stores the complete Gmail OAuth token bundle securely in iOS Keychain, clearing prior account metadata first.
    public static func storeGmailTokens(_ payload: GmailOAuthTokenPayload) {
        IntegrationCredentialStore.delete(.gmailAccessToken)
        IntegrationCredentialStore.delete(.gmailRefreshToken)
        IntegrationCredentialStore.delete(.gmailAccountEmail)
        IntegrationCredentialStore.delete(.gmailTokenExpiresAt)
        IntegrationCredentialStore.save(payload.accessToken, for: .gmailAccessToken)
        if let refreshToken = payload.refreshToken, !refreshToken.isEmpty {
            IntegrationCredentialStore.save(refreshToken, for: .gmailRefreshToken)
        }
        if let expiresIn = payload.expiresIn, expiresIn > 0 {
            let expiresAt = Date().addingTimeInterval(expiresIn).timeIntervalSince1970
            IntegrationCredentialStore.save(String(Int(expiresAt)), for: .gmailTokenExpiresAt)
        }
        if let email = payload.accountEmail, !email.isEmpty {
            IntegrationCredentialStore.save(email, for: .gmailAccountEmail)
        }
        setGmailSessionExpired(false)
    }

    /// Clears all locally persisted Gmail OAuth tokens & metadata from iOS Keychain.
    public static func clearGmailCredentials() {
        IntegrationCredentialStore.delete(.gmailAccessToken)
        IntegrationCredentialStore.delete(.gmailRefreshToken)
        IntegrationCredentialStore.delete(.gmailAccountEmail)
        IntegrationCredentialStore.delete(.gmailTokenExpiresAt)
        setGmailSessionExpired(false)
    }

    // MARK: - Notion & Readwise

    /// Normalizes a raw Notion database ID or pasted `notion.so` / `notion.site` database URL
    /// into a canonical hyphenated 36-character UUID, ignoring `?v=...` view query parameters.
    public static func normalizeNotionDatabaseID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Strip query parameters (`?v=...`) and URL fragments (`#...`) so view IDs are never matched.
        let withoutQuery = trimmed.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? trimmed
        let pathOnly = withoutQuery.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? withoutQuery

        let hyphenatedRegex = #/([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})/#
        if let lastHyphenated = pathOnly.matches(of: hyphenatedRegex).last {
            return String(lastHyphenated.output.1).lowercased()
        }

        let compactRegex = #/([0-9a-fA-F]{32})/#
        if let lastCompact = pathOnly.matches(of: compactRegex).last {
            let hex = String(lastCompact.output.1).lowercased()
            let i8 = hex.index(hex.startIndex, offsetBy: 8)
            let i12 = hex.index(i8, offsetBy: 4)
            let i16 = hex.index(i12, offsetBy: 4)
            let i20 = hex.index(i16, offsetBy: 4)
            return "\(hex[..<i8])-\(hex[i8..<i12])-\(hex[i12..<i16])-\(hex[i16..<i20])-\(hex[i20...])"
        }

        return trimmed
    }

    @discardableResult
    public func syncToNotion(
        apiKey: String,
        databaseID: String,
        article: NotionArticleSyncPayload
    ) async throws -> IntegrationSyncResult {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDB = Self.normalizeNotionDatabaseID(databaseID)
        guard !cleanKey.isEmpty, !cleanDB.isEmpty else {
            throw IntegrationsError.missingCredentials(String(localized: "Enter both your Notion Integration Token and Database ID."))
        }

        struct RequestBody: Encodable {
            let apiKey: String
            let databaseID: String
            let title: String
            let url: String
            let author: String
            let highlights: [String]
            let notes: [String]

            enum CodingKeys: String, CodingKey {
                case apiKey = "api_key"
                case databaseID = "database_id"
                case title
                case url
                case author
                case highlights
                case notes
            }
        }

        let body = RequestBody(
            apiKey: cleanKey,
            databaseID: cleanDB,
            title: article.title,
            url: article.url,
            author: article.author,
            highlights: article.highlights,
            notes: article.notes
        )
        let request = try await makeJSONRequest(path: "integrations/sync/notion", method: "POST", body: body)
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            if statusCode == 401 || statusCode == 403 || statusCode == 404 {
                Self.setNotionAuthInvalid(true)
            }
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Notion sync failed.")
            )
        }
        Self.setNotionAuthInvalid(false)
        return (try? JSONDecoder().decode(IntegrationSyncResult.self, from: data))
            ?? IntegrationSyncResult(ok: true, syncedCount: max(1, article.highlights.count))
    }

    public func importFromNotion(
        apiKey: String,
        databaseID: String,
        pageSize: Int = 50,
        maxPages: Int = 10,
        maxItems: Int = 500,
        updateAuthStatus: Bool = true
    ) async throws -> NotionImportResponse {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDB = Self.normalizeNotionDatabaseID(databaseID)
        guard !cleanKey.isEmpty, !cleanDB.isEmpty else {
            throw IntegrationsError.missingCredentials(String(localized: "Enter both your Notion Integration Token and Database ID."))
        }

        struct RequestBody: Encodable {
            let apiKey: String
            let databaseID: String
            let pageSize: Int
            let startCursor: String?

            enum CodingKeys: String, CodingKey {
                case apiKey = "api_key"
                case databaseID = "database_id"
                case pageSize = "page_size"
                case startCursor = "start_cursor"
            }
        }

        let clampedPageSize = max(1, min(pageSize, 100))
        let pageLimit = max(1, min(maxPages, 25))
        let itemLimit = max(1, min(maxItems, 1000))

        var allPages: [NotionImportedPage] = []
        var seenPageIDs = Set<String>()
        var seenCursors = Set<String>()
        var cursor: String?
        var finalHasMore = false
        var finalNextCursor: String?
        var lastMessage: String?

        for _ in 0..<pageLimit {
            let body = RequestBody(
                apiKey: cleanKey,
                databaseID: cleanDB,
                pageSize: clampedPageSize,
                startCursor: cursor
            )
            let request = try await makeJSONRequest(
                path: "integrations/sync/notion/import",
                method: "POST",
                body: body
            )
            let (data, statusCode) = try await execute(request)
            guard (200...299).contains(statusCode) else {
                if updateAuthStatus && (statusCode == 401 || statusCode == 403 || statusCode == 404) {
                    Self.setNotionAuthInvalid(true)
                }
                throw IntegrationsError.serverError(
                    statusCode: statusCode,
                    message: parseServerMessage(from: data) ?? String(localized: "Notion import failed.")
                )
            }
            if updateAuthStatus {
                Self.setNotionAuthInvalid(false)
            }
            let pageResponse = try JSONDecoder().decode(NotionImportResponse.self, from: data)
            lastMessage = pageResponse.message

            var addedThisPage = 0
            for page in pageResponse.pages {
                guard allPages.count < itemLimit else { break }
                let dedupKey = page.id.isEmpty ? "\(page.title)|\(page.url)" : page.id
                if seenPageIDs.insert(dedupKey).inserted {
                    allPages.append(page)
                    addedThisPage += 1
                }
            }

            let trimmedNext = pageResponse.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validNext = (trimmedNext?.isEmpty == false) ? trimmedNext : nil
            finalHasMore = pageResponse.hasMore && validNext != nil
            finalNextCursor = validNext

            guard pageResponse.hasMore,
                  let nextCursor = validNext,
                  allPages.count < itemLimit,
                  addedThisPage > 0,
                  seenCursors.insert(nextCursor).inserted
            else {
                break
            }
            cursor = nextCursor
        }

        return NotionImportResponse(
            ok: true,
            pages: allPages,
            count: allPages.count,
            hasMore: finalHasMore,
            nextCursor: finalNextCursor,
            message: lastMessage
        )
    }

    @discardableResult
    public func syncToReadwise(
        token: String,
        highlights: [ReadwiseHighlightPayload]
    ) async throws -> IntegrationSyncResult {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw IntegrationsError.missingCredentials(String(localized: "Enter your Readwise Access Token."))
        }
        guard !highlights.isEmpty else {
            throw IntegrationsError.missingCredentials(String(localized: "Highlight at least one passage in ReaderPod before syncing to Readwise."))
        }

        struct RequestBody: Encodable {
            let token: String
            let highlights: [ReadwiseHighlightPayload]
        }

        var request = try await makeAuthenticatedProductRequest(
            path: "integrations/sync/readwise",
            method: "POST",
            signInMessage: String(localized: "Sign in to your ReaderPod account to sync highlights to Readwise.")
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(RequestBody(token: cleanToken, highlights: highlights))

        let (data, http) = try await executeWithResponse(request)
        let statusCode = http.statusCode
        guard (200...299).contains(statusCode) else {
            if isReaderPodSessionAuthFailure(statusCode: statusCode, data: data, response: http) {
                throw IntegrationsError.readerPodSignInRequired(
                    String(localized: "Sign in to your ReaderPod account to sync highlights to Readwise.")
                )
            }
            if statusCode == 401 || statusCode == 403 {
                Self.setReadwiseAuthInvalid(true)
            }
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Readwise sync failed.")
            )
        }
        Self.setReadwiseAuthInvalid(false)
        return (try? JSONDecoder().decode(IntegrationSyncResult.self, from: data))
            ?? IntegrationSyncResult(ok: true, syncedCount: highlights.count)
    }

    public func validateNotionCredentials(apiKey: String, databaseID: String) async throws {
        _ = try await importFromNotion(
            apiKey: apiKey,
            databaseID: Self.normalizeNotionDatabaseID(databaseID),
            pageSize: 1,
            maxPages: 1,
            maxItems: 1,
            updateAuthStatus: false
        )
    }

    public func validateReadwiseToken(_ token: String) async throws {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw IntegrationsError.missingCredentials(String(localized: "Enter your Readwise Access Token."))
        }
        guard let url = URL(string: "https://readwise.io/api/v2/auth/") else {
            throw IntegrationsError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Token \(cleanToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Readwise rejected this access token.")
            )
        }
    }

    // MARK: - Personal API Tokens

    private struct TokenListResponse: Decodable {
        let tokens: [PersonalAPITokenDTO]?
    }

    public func listAPITokens() async throws -> [PersonalAPITokenDTO] {
        let request = try await makeRequest(path: "integrations/tokens", method: "GET")
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to load API tokens.")
            )
        }
        if let wrapped = try? JSONDecoder().decode(TokenListResponse.self, from: data),
           let tokens = wrapped.tokens {
            return tokens
        }
        if let direct = try? JSONDecoder().decode([PersonalAPITokenDTO].self, from: data) {
            return direct
        }
        return []
    }

    public func createAPIToken(name: String) async throws -> CreatedAPITokenDTO {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        struct RequestBody: Encodable {
            let name: String
        }
        let request = try await makeJSONRequest(
            path: "integrations/tokens",
            method: "POST",
            body: RequestBody(name: cleanName.isEmpty ? String(localized: "Personal Token") : cleanName)
        )
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to create API token.")
            )
        }
        return try JSONDecoder().decode(CreatedAPITokenDTO.self, from: data)
    }

    public func revokeAPIToken(id: String) async throws {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let request = try await makeRequest(path: "integrations/tokens/\(encodedID)", method: "DELETE")
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to revoke API token.")
            )
        }
    }

    // MARK: - Folio Memory (`MEMORY.md`)

    public func fetchFolioMemory() async throws -> FolioMemoryDocumentDTO {
        let request = try await makeAuthenticatedProductRequest(
            path: "folio/memory",
            method: "GET",
            signInMessage: String(localized: "Sign in to your ReaderPod account to view and edit Folio Memory.")
        )
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to load Folio Memory.")
            )
        }
        return try JSONDecoder().decode(FolioMemoryDocumentDTO.self, from: data)
    }

    public func saveFolioMemory(
        contentMarkdown: String,
        autoInjectEnabled: Bool
    ) async throws -> FolioMemoryDocumentDTO {
        var request = try await makeAuthenticatedProductRequest(
            path: "folio/memory",
            method: "PUT",
            signInMessage: String(localized: "Sign in to your ReaderPod account to save Folio Memory.")
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            FolioMemoryUpdateRequest(
                contentMarkdown: contentMarkdown,
                autoInjectEnabled: autoInjectEnabled
            )
        )
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to save Folio Memory.")
            )
        }
        return try JSONDecoder().decode(FolioMemoryDocumentDTO.self, from: data)
    }

    public func distillFolioMemory(
        recentHighlights: [FolioMemoryHighlightInput] = []
    ) async throws -> FolioMemoryDistillResponseDTO {
        var request = try await makeAuthenticatedProductRequest(
            path: "folio/memory/distill",
            method: "POST",
            signInMessage: String(localized: "Sign in to your ReaderPod account to suggest Folio Memory updates.")
        )
        request.timeoutInterval = 35
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = FolioMemoryDistillRequest(
            recentHighlights: recentHighlights.isEmpty ? nil : recentHighlights
        )
        request.httpBody = try JSONEncoder().encode(payload)
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? String(localized: "Unable to generate Folio Memory suggestions.")
            )
        }
        return try JSONDecoder().decode(FolioMemoryDistillResponseDTO.self, from: data)
    }

    // MARK: - Private HTTP Helpers

    private struct ServerErrorEnvelope: Decodable {
        let code: String?
        let errorCode: String?
        let error: String?
        let message: String?
        let detail: String?

        private enum CodingKeys: String, CodingKey {
            case code
            case errorCode = "error_code"
            case error
            case message
            case detail
        }

        var normalizedCode: String? {
            let raw = (code ?? errorCode)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (raw?.isEmpty == false) ? raw : nil
        }
    }

    private func endpointURL(path: String) throws -> URL {
        let rawBase = LiveServicesManager.apiBaseURL
        let base = rawBase.path.contains("/v1")
            ? rawBase
            : rawBase.appendingPathComponent("v1")
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = base.appendingPathComponent(cleanPath)
        guard url.scheme == "https" || url.scheme == "http" else {
            throw IntegrationsError.invalidEndpoint
        }
        return url
    }

    private func makeAuthenticatedProductRequest(
        path: String,
        method: String,
        signInMessage: String
    ) async throws -> URLRequest {
        guard let bearerToken = await resolveClerkBearerToken() else {
            throw IntegrationsError.readerPodSignInRequired(signInMessage)
        }
        let url = try endpointURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let userID = await MainActor.run(body: { LiveServicesManager.currentUserID }), !userID.isEmpty {
            request.setValue(userID, forHTTPHeaderField: "X-ReaderPod-User-Id")
        }
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func makeRequest(path: String, method: String) async throws -> URLRequest {
        let url = try endpointURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let userID = await MainActor.run(body: { LiveServicesManager.currentUserID }), !userID.isEmpty {
            request.setValue(userID, forHTTPHeaderField: "X-ReaderPod-User-Id")
        }
        if let bearerToken = await resolveClerkBearerToken() {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func resolveClerkBearerToken() async -> String? {
        let hasSignedInUser = await MainActor.run(body: { LiveServicesManager.currentUserID != nil })
        guard hasSignedInUser else { return nil }
        guard let token = try? await ClerkAuthTokenProvider().bearerToken() else {
            return nil
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func makeJSONRequest<Body: Encodable>(
        path: String,
        method: String,
        body: Body
    ) async throws -> URLRequest {
        var request = try await makeRequest(path: path, method: method)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func executeWithResponse(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await httpClient.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw IntegrationsError.invalidResponse
        }
        if !(200...299).contains(http.statusCode) {
            logger.debug("Integrations endpoint \(request.url?.path ?? "", privacy: .public) returned HTTP \(http.statusCode)")
        }
        return (data, http)
    }

    private func execute(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, http) = try await executeWithResponse(request)
        return (data, http.statusCode)
    }

    private func isReaderPodSessionAuthFailure(
        statusCode: Int,
        data: Data,
        response: HTTPURLResponse
    ) -> Bool {
        guard statusCode == 401 else { return false }
        let envelope = try? JSONDecoder().decode(ServerErrorEnvelope.self, from: data)
        if let code = envelope?.normalizedCode {
            if code.hasPrefix("readwise_") || code.hasPrefix("gmail_") {
                return false
            }
            let readerPodAuthCodes: Set<String> = [
                "sign_in_required",
                "unauthorized",
                "token_expired",
                "invalid_token",
                "session_expired",
                "authentication_required"
            ]
            if readerPodAuthCodes.contains(code) {
                return true
            }
        }
        if let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           challenge.hasPrefix("bearer") {
            return true
        }
        return false
    }

    private func parseServerMessage(from data: Data) -> String? {
        if let envelope = try? JSONDecoder().decode(ServerErrorEnvelope.self, from: data) {
            return envelope.message ?? envelope.error ?? envelope.detail
        }
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return String(raw.prefix(240))
        }
        return nil
    }
}

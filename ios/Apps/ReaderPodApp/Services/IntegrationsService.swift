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
    case invalidEndpoint
    case missingCredentials(String)
    case serverError(statusCode: Int, message: String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Integration endpoint URL could not be constructed."
        case .missingCredentials(let detail):
            return detail
        case .serverError(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Integration request failed with HTTP \(statusCode)."
            }
            return trimmed
        case .invalidResponse:
            return "Received an unexpected response from the ReaderPod integrations server."
        }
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
        estimatedReadMinutes: Int = 1,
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
        self.estimatedReadMinutes = max(1, estimatedReadMinutes)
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
            ?? "Untitled Newsletter"
        self.senderName = (try? container.decode(String.self, forKey: .senderName))
            ?? (try? container.decode(String.self, forKey: .sender))
            ?? (try? container.decode(String.self, forKey: .from))
            ?? "Newsletter"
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
            ?? max(1, Int((Double(max(1, decodedWords)) / 220.0).rounded()))
        self.estimatedReadMinutes = max(1, decodedMinutes)
        self.source = (try? container.decodeIfPresent(String.self, forKey: .source)) ?? "gmail"
        self.url = (try? container.decodeIfPresent(String.self, forKey: .url))
            ?? (try? container.decodeIfPresent(String.self, forKey: .canonicalURL))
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
            ?? "API Token"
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
        ]) ?? "API Token"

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
    case readwiseToken = "readerpod.integration.readwise.token"
    case gmailAccessToken = "readerpod.integration.gmail.accessToken"
    case gmailRefreshToken = "readerpod.integration.gmail.refreshToken"
    case gmailAccountEmail = "readerpod.integration.gmail.accountEmail"
    case gmailTokenExpiresAt = "readerpod.integration.gmail.expiresAt"
}

public enum IntegrationCredentialStore {
    private static let serviceName = ReaderPodLocalStorage.current.integrationCredentialServiceName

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
        let filename = "readerpod-highlights-\(dialect.fileSuffix)-\(UUID().uuidString).md"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try Data(markdown.utf8).write(to: fileURL, options: [.atomic, .completeFileProtection])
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

/// One operation, including an explicit browser fallback, stays bound to
/// the user who opened it. A different device library or session cannot resume it.
@MainActor
struct GmailSignInAttempt {
    private static let gate = GmailAuthorizationGate()
    private let scope: LocalImportScope
    private let operation: UUID

    init?(_ store: ReaderPodAppStore) {
        guard IntegrationsService.gmailProductAvailable, let scope = LocalImportScope(store) else { return nil }
        self.scope = scope
        self.operation = Self.gate.begin(owner: scope.audience, epoch: scope.epoch)
    }

    func current(_ store: ReaderPodAppStore) -> Bool {
        scope.current(store) && Self.gate.isCurrent(operation, owner: scope.audience, epoch: scope.epoch)
    }

    func prepare(_ url: URL, store: ReaderPodAppStore) -> Bool {
        current(store) && Self.gate.prepare(operation, authorizationURL: url, owner: scope.audience, epoch: scope.epoch)
    }

    func useBrowser(_ store: ReaderPodAppStore) -> Bool {
        current(store) && Self.gate.useBrowser(operation, owner: scope.audience, epoch: scope.epoch)
    }

    func cancel() { Self.gate.cancel(operation) }

    func receive(_ url: URL, store: ReaderPodAppStore) -> GmailAuthorizationGate.Receipt? {
        guard current(store) else { return nil }
        return Self.gate.receive(url, from: .system(operation), owner: scope.audience, epoch: scope.epoch)?.receipt
    }

    static func receiveBrowser(_ url: URL, store: ReaderPodAppStore) -> (Self, GmailAuthorizationGate.Receipt)? {
        guard IntegrationsService.gmailProductAvailable, let scope = LocalImportScope(store), scope.current(store),
              let result = gate.receive(url, from: .browser, owner: scope.audience, epoch: scope.epoch) else { return nil }
        return (Self(scope: scope, operation: result.operation), result.receipt)
    }

    private init(scope: LocalImportScope, operation: UUID) {
        self.scope = scope
        self.operation = operation
    }
}

@MainActor
public final class GmailOAuthSessionCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var activeSession: ASWebAuthenticationSession?

    public func startOAuth(url: URL, callbackScheme: String = "readerpod") async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callback: .customScheme(callbackScheme)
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
    // This paired release does not have a first-party account-bound Gmail
    // grant. Legacy device-global Google credentials must stay quiescent.
    public static var gmailProductAvailable: Bool { false }
    public static var forwardingProductAvailable: Bool { false }

    private static var gmailUnavailable: IntegrationsError {
        .serverError(statusCode: 503, message: "Gmail sync is unavailable.")
    }

    public static let shared = IntegrationsService()

    private let httpClient: ResilientHTTPClient
    private let logger = Logger(subsystem: "app.readerpod.ios", category: "IntegrationsService")

    public init(httpClient: ResilientHTTPClient = .shared) {
        self.httpClient = httpClient
    }

    #if DEBUG
    private var syntheticReceiptOrigin = false

    init(receiptTestClient: ResilientHTTPClient) {
        self.httpClient = receiptTestClient
        self.syntheticReceiptOrigin = true
    }
    #endif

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
        guard Self.gmailProductAvailable else { throw Self.gmailUnavailable }
        let request = try await makeRequest(path: "integrations/gmail/connect", method: "GET")
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? "Unable to fetch Gmail connect URL."
            )
        }
        let decoded = try JSONDecoder().decode(GmailConnectResponse.self, from: data)
        guard let raw = decoded.resolvedURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        return URL(string: raw)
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
        guard Self.gmailProductAvailable else { throw Self.gmailUnavailable }
        let cleanToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateRefresh = (refreshToken ?? IntegrationCredentialStore.load(.gmailRefreshToken))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRefresh = (candidateRefresh?.isEmpty == false) ? candidateRefresh : nil
        guard !cleanToken.isEmpty || resolvedRefresh != nil else {
            throw IntegrationsError.missingCredentials("Connect Gmail first to scan newsletter senders.")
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
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            if statusCode == 401 {
                Self.setGmailSessionExpired(true)
            }
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? "Unable to scan Gmail newsletter senders."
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
        guard Self.gmailProductAvailable else { throw Self.gmailUnavailable }
        let cleanToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateRefresh = (refreshToken ?? IntegrationCredentialStore.load(.gmailRefreshToken))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRefresh = (candidateRefresh?.isEmpty == false) ? candidateRefresh : nil
        guard !cleanToken.isEmpty || resolvedRefresh != nil else {
            throw IntegrationsError.missingCredentials("Connect Gmail first to sync newsletters.")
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
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            if statusCode == 401 {
                Self.setGmailSessionExpired(true)
            }
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? "Unable to sync Gmail newsletters."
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

    /// Extracts the normalized inbox token from a ReaderPod forwarding address
    /// (e.g. `reader-a7f2@mail.getreaderpod.app` -> `a7f2`).
    public static func extractForwardingToken(from forwardingAddress: String) -> String {
        let trimmed = forwardingAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let localPart = trimmed.split(separator: "@", maxSplits: 1).first.map(String.init) ?? trimmed
        if localPart.hasPrefix("reader-") {
            return String(localPart.dropFirst("reader-".count))
        }
        return localPart
    }

    /// Fetches forwarded newsletters received at the user's ReaderPod email address
    /// (`GET /v1/integrations/forwarding/inbox?token=<token>`).
    public func fetchForwardedNewsletters(forwardingAddress: String) async throws -> [GmailNewsletterDTO] {
        guard Self.forwardingProductAvailable else {
            throw IntegrationsError.serverError(statusCode: 503, message: "Email forwarding is unavailable.")
        }
        let token = Self.extractForwardingToken(from: forwardingAddress)
        guard !token.isEmpty else {
            throw IntegrationsError.missingCredentials("Your ReaderPod forwarding address is unavailable.")
        }

        let baseURL = try endpointURL(path: "integrations/forwarding/inbox")
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw IntegrationsError.invalidEndpoint
        }
        components.queryItems = [URLQueryItem(name: "token", value: token)]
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
        if let bearerToken = await resolveClerkBearerToken() {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }

        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? "Unable to check forwarded newsletters."
            )
        }
        let decoded = try JSONDecoder().decode(ForwardingInboxResponse.self, from: data)
        return decoded.items ?? decoded.newsletters ?? []
    }

    private static let gmailSessionExpiredKey = ReaderPodLocalStorage.current.gmailSessionExpiredDefaultsKey
    /// Returns `true` when either a Gmail access token or refresh token is stored in Keychain.
    public static func hasGmailCredentials() -> Bool {
        guard gmailProductAvailable else { return false }
        return IntegrationCredentialStore.hasCredential(.gmailAccessToken)
            || IntegrationCredentialStore.hasCredential(.gmailRefreshToken)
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

    /// Fetches the connected Gmail email address via Google Gmail Profile API (`gmail.readonly` scope).
    public func fetchGmailAccountEmail(accessToken: String) async -> String? {
        guard Self.gmailProductAvailable else { return nil }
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
    static func storeGmailTokens(_ payload: GmailAuthorizationGate.Tokens) {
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

    // MARK: - Readwise

    func syncToReadwise(
        action: IntegrationAction,
        token: String,
        highlights: [ReadwiseHighlightPayload]
    ) async throws -> ReadwiseReceipt {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw IntegrationsError.missingCredentials("Enter your Readwise Access Token.")
        }
        guard !highlights.isEmpty else {
            throw IntegrationsError.missingCredentials("Highlight at least one passage in ReaderPod before syncing to Readwise.")
        }

        struct RequestBody: Encodable {
            let token: String
            let highlights: [ReadwiseHighlightPayload]
        }

        let data = try await submitReadwise(
            RequestBody(token: cleanToken, highlights: highlights), action: action
        )
        return try IntegrationReceipt.readwise(data, submitted: highlights.count)
    }

    func validateReadwiseToken(_ token: String, action: IntegrationAction) async throws {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw IntegrationsError.missingCredentials("Enter your Readwise Access Token.")
        }
        guard let url = URL(string: "https://readwise.io/api/v2/auth/") else {
            throw IntegrationsError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Token \(cleanToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard action.target == .readwise, cleanToken.rangeOfCharacter(from: .controlCharacters) == nil,
              await action.isCurrent() else { throw IntegrationActionError.changed }
        // Readwise documents AUTH as HTTP 204. A login page or arbitrary
        // successful JSON response isn't evidence for the submitted token.
        let (_, http) = try await sendOnce(request, action: action)
        guard http.statusCode == 204 else {
            throw IntegrationsError.serverError(statusCode: http.statusCode, message: "Couldn’t verify this token.")
        }
    }

    private struct SubmissionFailure: Decodable {
        let ok: Bool
        let code: String
    }

    private func submitReadwise<Body: Encodable & Sendable>(
        _ body: Body, action: IntegrationAction
    ) async throws -> Data {
        let path = "integrations/sync/readwise"
        var url = try endpointURL(path: path)
        #if DEBUG
        if syntheticReceiptOrigin {
            guard let origin = URL(string: "https://receipts.readerpod.invalid/v1") else {
                throw IntegrationActionError.unavailable
            }
            url = origin.appendingPathComponent(path)
        }
        #endif
        guard action.target == .readwise, await action.isCurrent(), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw IntegrationActionError.unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(body)
        if action.scope.owner != nil {
            guard let token = try await action.credential(url), !token.isEmpty else {
                throw IntegrationActionError.changed
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, http) = try await sendOnce(request, action: action)
        guard http.statusCode == 200 else {
            guard http.mimeType?.lowercased() == "application/json" else { throw IntegrationActionError.unconfirmed }
            let error = try? JSONDecoder().decode(SubmissionFailure.self, from: data)
            if http.statusCode == 413, error?.ok == false,
               error?.code == "READWISE_PAYLOAD_LIMIT" {
                throw IntegrationsError.serverError(statusCode: 413, message: "Too large to send without truncation.")
            }
            if http.statusCode == 400, error?.ok == false,
               error?.code == "READWISE_PAYLOAD_INVALID" {
                throw IntegrationsError.serverError(statusCode: 400, message: "Invalid fields. Nothing was sent.")
            }
            throw IntegrationActionError.unconfirmed
        }
        guard http.mimeType?.lowercased() == "application/json" else { throw IntegrationsError.invalidResponse }
        return data
    }

    /// Never replay a third-party POST when the outcome is unknown. The API
    /// session refuses redirects for writes and authenticated reads.
    private func sendOnce(
        _ request: URLRequest, action: IntegrationAction
    ) async throws -> (Data, HTTPURLResponse) {
        guard await action.isCurrent() else { throw IntegrationActionError.changed }
        let (data, response) = try await httpClient.dataOnce(for: request)
        guard await action.isCurrent() else { throw IntegrationActionError.changed }
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw IntegrationActionError.unconfirmed
        }
        return (data, http)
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
                message: parseServerMessage(from: data) ?? "Unable to load API tokens."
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
            body: RequestBody(name: cleanName.isEmpty ? "Personal Token" : cleanName)
        )
        let (data, statusCode) = try await execute(request)
        guard (200...299).contains(statusCode) else {
            throw IntegrationsError.serverError(
                statusCode: statusCode,
                message: parseServerMessage(from: data) ?? "Unable to create API token."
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
                message: parseServerMessage(from: data) ?? "Unable to revoke API token."
            )
        }
    }

    // MARK: - Private HTTP Helpers

    private func endpointURL(path: String) throws -> URL {
        let base = LiveServicesManager.apiBaseURL
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = base.appendingPathComponent(cleanPath)
        guard url.scheme == "https" || url.scheme == "http" else {
            throw IntegrationsError.invalidEndpoint
        }
        return url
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

    private func execute(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await httpClient.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw IntegrationsError.invalidResponse
        }
        if !(200...299).contains(http.statusCode) {
            logger.debug("Integrations endpoint \(request.url?.path ?? "", privacy: .private) returned HTTP \(http.statusCode)")
        }
        return (data, http.statusCode)
    }

    private func parseServerMessage(from data: Data) -> String? {
        struct ErrorEnvelope: Decodable {
            let error: String?
            let message: String?
            let detail: String?
        }
        if let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) {
            return envelope.message ?? envelope.error ?? envelope.detail
        }
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return String(raw.prefix(240))
        }
        return nil
    }
}

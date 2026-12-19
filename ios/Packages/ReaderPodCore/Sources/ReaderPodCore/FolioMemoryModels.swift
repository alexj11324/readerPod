import Foundation

public struct FolioMemorySection: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    public let heading: String
    public var items: [String]

    public init(heading: String, items: [String] = []) {
        self.heading = heading
        self.items = items
    }
}

public struct FolioMemoryDocumentDTO: Codable, Equatable, Sendable {
    public let contentMarkdown: String
    public let autoInjectEnabled: Bool
    public let updatedAt: String?
    public let sections: [FolioMemorySection]
    public let byteLength: Int
    public let maxBytes: Int
    public let isStarterTemplate: Bool

    enum CodingKeys: String, CodingKey {
        case contentMarkdown = "content_markdown"
        case autoInjectEnabled = "auto_inject_enabled"
        case updatedAt = "updated_at"
        case sections
        case byteLength = "byte_length"
        case maxBytes = "max_bytes"
        case isStarterTemplate = "is_starter_template"
    }

    public init(
        contentMarkdown: String,
        autoInjectEnabled: Bool,
        updatedAt: String? = nil,
        sections: [FolioMemorySection],
        byteLength: Int? = nil,
        maxBytes: Int = FolioMemoryDocumentCodec.maxUTF8Bytes,
        isStarterTemplate: Bool = false
    ) {
        self.contentMarkdown = contentMarkdown
        self.autoInjectEnabled = autoInjectEnabled
        self.updatedAt = updatedAt
        self.sections = sections
        self.byteLength = byteLength ?? FolioMemoryDocumentCodec.utf8ByteCount(of: contentMarkdown)
        self.maxBytes = maxBytes
        self.isStarterTemplate = isStarterTemplate
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let markdown = try container.decode(String.self, forKey: .contentMarkdown)
        self.contentMarkdown = markdown
        self.autoInjectEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoInjectEnabled) ?? true
        self.updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        self.sections = try container.decodeIfPresent([FolioMemorySection].self, forKey: .sections)
            ?? FolioMemoryDocumentCodec.parseSections(from: markdown)
        self.byteLength = try container.decodeIfPresent(Int.self, forKey: .byteLength)
            ?? FolioMemoryDocumentCodec.utf8ByteCount(of: markdown)
        self.maxBytes = try container.decodeIfPresent(Int.self, forKey: .maxBytes)
            ?? FolioMemoryDocumentCodec.maxUTF8Bytes
        self.isStarterTemplate = try container.decodeIfPresent(Bool.self, forKey: .isStarterTemplate) ?? false
    }
}

public struct FolioMemoryUpdateRequest: Codable, Equatable, Sendable {
    public let contentMarkdown: String
    public let autoInjectEnabled: Bool?

    enum CodingKeys: String, CodingKey {
        case contentMarkdown = "content_markdown"
        case autoInjectEnabled = "auto_inject_enabled"
    }

    public init(contentMarkdown: String, autoInjectEnabled: Bool? = nil) {
        self.contentMarkdown = contentMarkdown
        self.autoInjectEnabled = autoInjectEnabled
    }
}

public struct FolioMemoryHighlightInput: Codable, Equatable, Sendable {
    public let quote: String
    public let note: String?
    public let articleTitle: String?

    enum CodingKeys: String, CodingKey {
        case quote
        case note
        case articleTitle = "article_title"
    }

    public init(quote: String, note: String? = nil, articleTitle: String? = nil) {
        self.quote = quote
        self.note = note
        self.articleTitle = articleTitle
    }
}

public struct FolioMemoryDistillRequest: Codable, Equatable, Sendable {
    public let recentHighlights: [FolioMemoryHighlightInput]?

    enum CodingKeys: String, CodingKey {
        case recentHighlights = "recent_highlights"
    }

    public init(recentHighlights: [FolioMemoryHighlightInput]? = nil) {
        self.recentHighlights = recentHighlights
    }
}

public struct FolioMemoryStructuredAdditionDTO: Codable, Equatable, Hashable, Sendable {
    public let section: String
    public let entry: String

    public init(section: String, entry: String) {
        self.section = section
        self.entry = entry
    }
}

public struct FolioMemoryDistillResponseDTO: Codable, Equatable, Sendable {
    public let proposedMarkdown: String
    public let additions: [String]
    public let structuredAdditions: [FolioMemoryStructuredAdditionDTO]
    public let currentMarkdown: String?
    public let unchanged: Bool

    enum CodingKeys: String, CodingKey {
        case proposedMarkdown = "proposed_markdown"
        case additions
        case structuredAdditions = "structured_additions"
        case currentMarkdown = "current_markdown"
        case unchanged
    }

    public init(
        proposedMarkdown: String,
        additions: [String],
        structuredAdditions: [FolioMemoryStructuredAdditionDTO] = [],
        currentMarkdown: String? = nil,
        unchanged: Bool? = nil
    ) {
        self.proposedMarkdown = proposedMarkdown
        self.additions = additions
        self.structuredAdditions = structuredAdditions
        self.currentMarkdown = currentMarkdown
        self.unchanged = unchanged ?? additions.isEmpty
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.proposedMarkdown = try container.decode(String.self, forKey: .proposedMarkdown)
        let additions = try container.decodeIfPresent([String].self, forKey: .additions) ?? []
        self.additions = additions
        self.structuredAdditions = try container.decodeIfPresent([FolioMemoryStructuredAdditionDTO].self, forKey: .structuredAdditions) ?? []
        self.currentMarkdown = try container.decodeIfPresent(String.self, forKey: .currentMarkdown)
        self.unchanged = try container.decodeIfPresent(Bool.self, forKey: .unchanged) ?? additions.isEmpty
    }
}

public enum FolioMemoryDocumentCodec: Sendable {
    public static let maxUTF8Bytes: Int = 16 * 1024

    public static let defaultSectionHeadings: [String] = [
        "Background",
        "Interests",
        "Current Focus",
        "Reading Style",
    ]

    public static let starterMarkdown: String =
        "# Reading Memory\n\n" +
        "## Background\n\n" +
        "## Interests\n\n" +
        "## Current Focus\n\n" +
        "## Reading Style\n"

    public static func utf8ByteCount(of markdown: String) -> Int {
        markdown.utf8.count
    }

    public static func exceedsByteLimit(_ markdown: String) -> Bool {
        utf8ByteCount(of: markdown) > maxUTF8Bytes
    }

    public static func parseSections(from markdown: String) -> [FolioMemorySection] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var sections: [FolioMemorySection] = []
        var leadingItems: [String] = []

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            if let match = line.firstMatch(of: /^#\s+(.+)$/) {
                let heading = String(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
                if heading.lowercased() == "reading memory" {
                    continue
                }
                if !heading.isEmpty {
                    sections.append(FolioMemorySection(heading: heading, items: []))
                }
                continue
            }

            if let match = line.firstMatch(of: /^#{2,6}\s+(.+)$/) {
                let heading = String(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
                if !heading.isEmpty {
                    sections.append(FolioMemorySection(heading: heading, items: []))
                }
                continue
            }

            let cleanedItem: String
            if let bulletMatch = line.firstMatch(of: /^(?:[-*•]|\d{1,3}[.)])\s*(.*)$/) {
                cleanedItem = String(bulletMatch.1).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                cleanedItem = line
            }
            if cleanedItem.isEmpty { continue }

            if sections.isEmpty {
                leadingItems.append(cleanedItem)
            } else {
                sections[sections.count - 1].items.append(cleanedItem)
            }
        }

        if !leadingItems.isEmpty {
            sections.insert(FolioMemorySection(heading: "Notes", items: leadingItems), at: 0)
        }
        return sections
    }

    public static func ensureStarterSections(in sections: [FolioMemorySection]) -> [FolioMemorySection] {
        if !sections.isEmpty {
            return sections
        }
        return defaultSectionHeadings.map { FolioMemorySection(heading: $0, items: []) }
    }

    public static func serialize(
        sections: [FolioMemorySection],
        title: String = "Reading Memory"
    ) -> String {
        let cleanTitle = sanitizeSingleLine(title)
        var blocks: [String] = ["# \(cleanTitle.isEmpty ? "Reading Memory" : cleanTitle)"]

        for section in sections {
            let heading = sanitizeSingleLine(section.heading)
            guard !heading.isEmpty else { continue }
            let bullets = section.items
                .map(sanitizeSingleLine)
                .filter { !$0.isEmpty }
                .map { "- \($0)" }
            if bullets.isEmpty {
                blocks.append("## \(heading)")
            } else {
                blocks.append("## \(heading)\n\(bullets.joined(separator: "\n"))")
            }
        }

        return blocks.joined(separator: "\n\n") + "\n"
    }

    public static func addingItem(
        _ rawItem: String,
        toSection heading: String,
        in sections: [FolioMemorySection]
    ) -> [FolioMemorySection] {
        let cleanItem = sanitizeSingleLine(rawItem)
        let cleanHeading = sanitizeSingleLine(heading)
        guard !cleanItem.isEmpty, !cleanHeading.isEmpty else { return sections }

        var updated = ensureStarterSections(in: sections)
        let targetKey = cleanHeading.lowercased()
        let itemKey = cleanItem.lowercased()

        if let idx = updated.firstIndex(where: { $0.heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetKey }) {
            if !updated[idx].items.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == itemKey }) {
                updated[idx].items.append(cleanItem)
            }
        } else {
            updated.append(FolioMemorySection(heading: cleanHeading, items: [cleanItem]))
        }
        return updated
    }

    public static func removingItem(
        at index: Int,
        fromSection heading: String,
        in sections: [FolioMemorySection]
    ) -> [FolioMemorySection] {
        let targetKey = heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var updated = sections
        guard let sectionIndex = updated.firstIndex(where: {
            $0.heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetKey
        }) else {
            return sections
        }
        guard updated[sectionIndex].items.indices.contains(index) else {
            return sections
        }
        updated[sectionIndex].items.remove(at: index)
        return updated
    }

    private static func sanitizeSingleLine(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacing(/\s+/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum MCPAgentClientKind: String, CaseIterable, Identifiable, Sendable {
    case claudeCode = "claude_code"
    case cursor = "cursor"
    case antigravity = "antigravity"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .cursor: return "Cursor"
        case .antigravity: return "Antigravity"
        }
    }
}

public enum MCPAgentConfigurationBuilder: Sendable {
    public static let tokenPlaceholder = "<YOUR_API_TOKEN>"

    public static func mcpEndpointURL(from apiBaseURL: URL) -> URL? {
        guard apiBaseURL.scheme?.lowercased() == "https",
              let host = apiBaseURL.host,
              !host.isEmpty else {
            return nil
        }
        let base = apiBaseURL.path.contains("/v1")
            ? apiBaseURL
            : apiBaseURL.appendingPathComponent("v1")
        return base.appendingPathComponent("mcp")
    }

    public static func configurationSnippet(
        for client: MCPAgentClientKind,
        endpointURL: URL
    ) -> String {
        let escapedURL = escapeJSONString(endpointURL.absoluteString)
        let bearer = "Bearer \(tokenPlaceholder)"
        switch client {
        case .claudeCode:
            return """
            {
              "mcpServers": {
                "readerpod": {
                  "type": "http",
                  "url": "\(escapedURL)",
                  "headers": {
                    "Authorization": "\(bearer)"
                  }
                }
              }
            }
            """
        case .cursor:
            return """
            {
              "mcpServers": {
                "readerpod": {
                  "url": "\(escapedURL)",
                  "headers": {
                    "Authorization": "\(bearer)"
                  }
                }
              }
            }
            """
        case .antigravity:
            return """
            {
              "mcpServers": {
                "readerpod": {
                  "serverUrl": "\(escapedURL)",
                  "headers": {
                    "Authorization": "\(bearer)"
                  }
                }
              }
            }
            """
        }
    }

    private static func escapeJSONString(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

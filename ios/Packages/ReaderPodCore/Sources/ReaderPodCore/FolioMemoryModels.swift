import Foundation

public struct FolioMemoryEntry: Codable, Equatable, Hashable, Sendable {
    public let text: String
    public let sourceItemID: String?
    public let sourceTitle: String?
    public let recordedAt: String?
    public let supersedesText: String?

    public var hasProvenance: Bool {
        (sourceTitle?.isEmpty == false) || (recordedAt?.isEmpty == false) || (sourceItemID?.isEmpty == false)
    }

    enum CodingKeys: String, CodingKey {
        case text
        case sourceItemID = "source_item_id"
        case sourceTitle = "source_title"
        case recordedAt = "recorded_at"
        case supersedesText = "supersedes_text"
    }

    public init(
        text: String,
        sourceItemID: String? = nil,
        sourceTitle: String? = nil,
        recordedAt: String? = nil,
        supersedesText: String? = nil
    ) {
        self.text = text
        self.sourceItemID = sourceItemID
        self.sourceTitle = sourceTitle
        self.recordedAt = recordedAt
        self.supersedesText = supersedesText
    }
}

public struct FolioMemorySection: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    public let heading: String
    public var items: [String] {
        didSet {
            entries = items.map { FolioMemoryDocumentCodec.parseEntry(from: $0) }
        }
    }
    public var entries: [FolioMemoryEntry]

    enum CodingKeys: String, CodingKey {
        case heading
        case items
        case entries
    }

    public init(
        heading: String,
        items: [String] = [],
        entries: [FolioMemoryEntry]? = nil
    ) {
        self.heading = heading
        if let entries {
            self.entries = entries
            self.items = items.isEmpty
                ? entries.map { FolioMemoryDocumentCodec.formatEntry($0) }.filter { !$0.isEmpty }
                : items
        } else {
            self.items = items
            self.entries = items.map { FolioMemoryDocumentCodec.parseEntry(from: $0) }
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.heading = try container.decode(String.self, forKey: .heading)
        let decodedItems = try container.decodeIfPresent([String].self, forKey: .items) ?? []
        if let decodedEntries = try container.decodeIfPresent([FolioMemoryEntry].self, forKey: .entries),
           !decodedEntries.isEmpty || decodedItems.isEmpty {
            self.entries = decodedEntries
            self.items = decodedItems.isEmpty
                ? decodedEntries.map { FolioMemoryDocumentCodec.formatEntry($0) }.filter { !$0.isEmpty }
                : decodedItems
        } else {
            self.items = decodedItems
            self.entries = decodedItems.map { FolioMemoryDocumentCodec.parseEntry(from: $0) }
        }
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
    public let itemID: String?
    public let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case quote
        case note
        case articleTitle = "article_title"
        case itemID = "item_id"
        case createdAt = "created_at"
    }

    public init(
        quote: String,
        note: String? = nil,
        articleTitle: String? = nil,
        itemID: String? = nil,
        createdAt: String? = nil
    ) {
        self.quote = quote
        self.note = note
        self.articleTitle = articleTitle
        self.itemID = itemID
        self.createdAt = createdAt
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

public enum FolioMemoryProposalAction: String, Codable, Equatable, Hashable, Sendable {
    case add
    case update
}

public struct FolioMemoryDistillProposalDTO: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String {
        "\(action.rawValue)|\(section.lowercased())|\(text.lowercased())|\(replacesText?.lowercased() ?? "")"
    }

    public let action: FolioMemoryProposalAction
    public let section: String
    public let text: String
    public let replacesText: String?
    public let sourceItemID: String?
    public let sourceTitle: String?
    public let recordedAt: String?

    public var hasProvenance: Bool {
        (sourceTitle?.isEmpty == false) || (recordedAt?.isEmpty == false) || (sourceItemID?.isEmpty == false)
    }

    enum CodingKeys: String, CodingKey {
        case action
        case section
        case text
        case replacesText = "replaces_text"
        case sourceItemID = "source_item_id"
        case sourceTitle = "source_title"
        case recordedAt = "recorded_at"
    }

    public init(
        action: FolioMemoryProposalAction = .add,
        section: String,
        text: String,
        replacesText: String? = nil,
        sourceItemID: String? = nil,
        sourceTitle: String? = nil,
        recordedAt: String? = nil
    ) {
        self.action = action
        self.section = section
        self.text = text
        self.replacesText = replacesText
        self.sourceItemID = sourceItemID
        self.sourceTitle = sourceTitle
        self.recordedAt = recordedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawAction = try container.decodeIfPresent(String.self, forKey: .action)?.lowercased() ?? "add"
        self.action = FolioMemoryProposalAction(rawValue: rawAction) ?? .add
        self.section = try container.decode(String.self, forKey: .section)
        self.text = try container.decode(String.self, forKey: .text)
        self.replacesText = try container.decodeIfPresent(String.self, forKey: .replacesText)
        self.sourceItemID = try container.decodeIfPresent(String.self, forKey: .sourceItemID)
        self.sourceTitle = try container.decodeIfPresent(String.self, forKey: .sourceTitle)
        self.recordedAt = try container.decodeIfPresent(String.self, forKey: .recordedAt)
    }
}

public struct FolioMemoryDistillResponseDTO: Codable, Equatable, Sendable {
    public let proposedMarkdown: String
    public let additions: [String]
    public let structuredAdditions: [FolioMemoryStructuredAdditionDTO]
    public let proposals: [FolioMemoryDistillProposalDTO]
    public let currentMarkdown: String?
    public let unchanged: Bool

    /// Returns structured proposals when provided by the server, falling back cleanly
    /// to legacy `structuredAdditions` or `additions` for D6 backward compatibility.
    public var effectiveProposals: [FolioMemoryDistillProposalDTO] {
        if !proposals.isEmpty {
            return proposals
        }
        if !structuredAdditions.isEmpty {
            return structuredAdditions.map {
                let parsed = FolioMemoryDocumentCodec.parseEntry(from: $0.entry)
                return FolioMemoryDistillProposalDTO(
                    action: .add,
                    section: $0.section,
                    text: parsed.text,
                    sourceItemID: parsed.sourceItemID,
                    sourceTitle: parsed.sourceTitle,
                    recordedAt: parsed.recordedAt
                )
            }
        }
        return additions.map { raw in
            if let match = raw.firstMatch(of: /^\[([^\]]+)\]\s*(.+)$/) {
                let section = String(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
                let parsed = FolioMemoryDocumentCodec.parseEntry(from: String(match.2))
                return FolioMemoryDistillProposalDTO(
                    action: .add,
                    section: section,
                    text: parsed.text,
                    sourceItemID: parsed.sourceItemID,
                    sourceTitle: parsed.sourceTitle,
                    recordedAt: parsed.recordedAt
                )
            }
            let parsed = FolioMemoryDocumentCodec.parseEntry(from: raw)
            return FolioMemoryDistillProposalDTO(
                action: .add,
                section: "Notes",
                text: parsed.text,
                sourceItemID: parsed.sourceItemID,
                sourceTitle: parsed.sourceTitle,
                recordedAt: parsed.recordedAt
            )
        }
    }

    enum CodingKeys: String, CodingKey {
        case proposedMarkdown = "proposed_markdown"
        case additions
        case structuredAdditions = "structured_additions"
        case proposals
        case currentMarkdown = "current_markdown"
        case unchanged
    }

    public init(
        proposedMarkdown: String,
        additions: [String],
        structuredAdditions: [FolioMemoryStructuredAdditionDTO] = [],
        proposals: [FolioMemoryDistillProposalDTO] = [],
        currentMarkdown: String? = nil,
        unchanged: Bool? = nil
    ) {
        self.proposedMarkdown = proposedMarkdown
        self.additions = additions
        self.structuredAdditions = structuredAdditions
        self.proposals = proposals
        self.currentMarkdown = currentMarkdown
        self.unchanged = unchanged ?? (proposals.isEmpty && additions.isEmpty)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.proposedMarkdown = try container.decode(String.self, forKey: .proposedMarkdown)
        let additions = try container.decodeIfPresent([String].self, forKey: .additions) ?? []
        self.additions = additions
        self.structuredAdditions = try container.decodeIfPresent([FolioMemoryStructuredAdditionDTO].self, forKey: .structuredAdditions) ?? []
        let proposals = try container.decodeIfPresent([FolioMemoryDistillProposalDTO].self, forKey: .proposals) ?? []
        self.proposals = proposals
        self.currentMarkdown = try container.decodeIfPresent(String.self, forKey: .currentMarkdown)
        self.unchanged = try container.decodeIfPresent(Bool.self, forKey: .unchanged) ?? (proposals.isEmpty && additions.isEmpty)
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

    public static func sanitizeSourceItemID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              trimmed.wholeMatch(of: /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/) != nil else {
            return nil
        }
        return trimmed
    }

    public static func sanitizeSourceTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = sanitizeSingleLine(raw)
            .replacingOccurrences(of: "[", with: "(")
            .replacingOccurrences(of: "]", with: ")")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(120))
    }

    public static func normalizeRecordedAt(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.firstMatch(of: /^(\d{4})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])(?:$|T)/),
              let year = Int(match.1),
              let month = Int(match.2),
              let day = Int(match.3) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else {
            return nil
        }
        return "\(match.1)-\(match.2)-\(match.3)"
    }

    public static func formatISODate(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Formats a structured entry into human-readable, backward-compatible Markdown bullet text:
    /// - Plain bullet: `Likes systems architecture`
    /// - Cited bullet: `Prefers usage-based pricing · [Pricing in AI](readerpod://item/item_123) · 2026-12-19`
    public static func formatEntry(_ entry: FolioMemoryEntry) -> String {
        let cleanText = String(sanitizeSingleLine(entry.text).prefix(240))
        guard !cleanText.isEmpty else { return "" }

        let sourceID = sanitizeSourceItemID(entry.sourceItemID)
        let sourceTitle = sanitizeSourceTitle(entry.sourceTitle)
        let recordedAt = normalizeRecordedAt(entry.recordedAt)

        var parts: [String] = [cleanText]
        if let sourceID, let sourceTitle {
            parts.append("[\(sourceTitle)](readerpod://item/\(sourceID))")
        } else if let sourceID {
            parts.append("[Source](readerpod://item/\(sourceID))")
        } else if let sourceTitle {
            parts.append("[\(sourceTitle)](readerpod://source)")
        }
        if let recordedAt {
            parts.append(recordedAt)
        }
        return parts.joined(separator: " · ")
    }

    /// Parses a raw Markdown bullet line (without leading `- `) into a structured `FolioMemoryEntry`.
    /// Plain bullets without provenance return nil for optional metadata fields.
    public static func parseEntry(from rawItem: String) -> FolioMemoryEntry {
        var remaining = String(sanitizeSingleLine(rawItem).prefix(400))
        var recordedAt: String?
        var sourceItemID: String?
        var sourceTitle: String?

        if let dateMatch = remaining.firstMatch(of: /\s*·\s*(\d{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01]))$/) {
            let prefix = String(remaining[..<dateMatch.range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty, let validDate = normalizeRecordedAt(String(dateMatch.1)) {
                recordedAt = validDate
                remaining = prefix
            }
        }

        if let linkMatch = remaining.firstMatch(
            of: /\s*·\s*\[([^\]]*)\]\(readerpod:\/\/(?:item\/([A-Za-z0-9._-]+)|source)\)$/
        ) {
            let prefix = String(remaining[..<linkMatch.range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                let rawTitle = String(linkMatch.1).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawID = linkMatch.2.map { String($0) }
                sourceItemID = sanitizeSourceItemID(rawID)
                sourceTitle = rawTitle.isEmpty ? nil : rawTitle
                remaining = prefix
            }
        }

        return FolioMemoryEntry(
            text: remaining,
            sourceItemID: sourceItemID,
            sourceTitle: sourceTitle,
            recordedAt: recordedAt
        )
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
        let itemClaimKey = parseEntry(from: cleanItem).text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let idx = updated.firstIndex(where: { $0.heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetKey }) {
            if !updated[idx].items.contains(where: {
                parseEntry(from: $0).text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == itemClaimKey
            }) {
                updated[idx].items.append(cleanItem)
            }
        } else {
            updated.append(FolioMemorySection(heading: cleanHeading, items: [cleanItem]))
        }
        return updated
    }

    public static func addingEntry(
        _ entry: FolioMemoryEntry,
        toSection heading: String,
        in sections: [FolioMemorySection]
    ) -> [FolioMemorySection] {
        let formatted = formatEntry(entry)
        guard !formatted.isEmpty else { return sections }
        return addingItem(formatted, toSection: heading, in: sections)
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

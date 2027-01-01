import CryptoKit
import Foundation
import GRDB

// MARK: - Delta Sync Models

public enum SyncEntityType: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case libraryItem = "library_item"
    case highlight
    case note
    case readingProgress = "reading_progress"
    case listeningProgress = "listening_progress"
    case historyEvent = "history_event"
}

public enum SyncOperation: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case upsert
    case delete
}

public struct DeltaSyncChange: Codable, Equatable, Sendable, Identifiable {
    public var id: Int64 { seq }
    public let seq: Int64
    public let entityType: SyncEntityType
    public let entityID: String
    public let operation: SyncOperation
    public let entityVersion: Int
    public let payloadJSON: String
    public let originDeviceID: String
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case seq
        case entityType = "entity_type"
        case entityID = "entity_id"
        case operation
        case entityVersion = "entity_version"
        case payloadJSON = "payload_json"
        case originDeviceID = "origin_device_id"
        case createdAt = "created_at"
    }

    public init(
        seq: Int64,
        entityType: SyncEntityType,
        entityID: String,
        operation: SyncOperation,
        entityVersion: Int,
        payloadJSON: String = "{}",
        originDeviceID: String,
        createdAt: Date = Date()
    ) {
        self.seq = seq
        self.entityType = entityType
        self.entityID = entityID
        self.operation = operation
        self.entityVersion = entityVersion
        self.payloadJSON = payloadJSON
        self.originDeviceID = originDeviceID
        self.createdAt = createdAt
    }
}

/// A server-owned correction hint in an existing library-item delta. It carries
/// no body, storage key or user annotation. Only the authorized stored endpoint
/// may supply the edition.
public struct ApprovedArticleCorrectionHint: Codable, Equatable, Sendable {
    public let articleID: String
    public let contentVersion: Int

    enum CodingKeys: String, CodingKey {
        case articleID = "article_id"
        case contentVersion = "approved_article_version"
    }

    public init(articleID: String, contentVersion: Int) {
        self.articleID = articleID
        self.contentVersion = contentVersion
    }
}

public struct SyncPullChangeDTO: Codable, Equatable, Sendable, Identifiable {
    public static let correctionOrigin = "server:article-correction"
    public var id: Int64 { seq }
    public let seq: Int64
    public let entityType: SyncEntityType
    public let entityID: String
    public let operation: SyncOperation
    public let entityVersion: Int
    public let originDeviceID: String
    public let createdAt: Date
    public let approvedCorrection: ApprovedArticleCorrectionHint?

    enum CodingKeys: String, CodingKey {
        case seq
        case entityType = "entity_type"
        case entityID = "entity_id"
        case operation
        case entityVersion = "entity_version"
        case originDeviceID = "origin_device_id"
        case createdAt = "created_at"
        case approvedCorrection = "payload"
    }

    public init(
        seq: Int64,
        entityType: SyncEntityType,
        entityID: String,
        operation: SyncOperation,
        entityVersion: Int,
        originDeviceID: String,
        createdAt: Date = Date(),
        approvedCorrection: ApprovedArticleCorrectionHint? = nil
    ) {
        self.seq = seq
        self.entityType = entityType
        self.entityID = entityID
        self.operation = operation
        self.entityVersion = entityVersion
        self.originDeviceID = originDeviceID
        self.createdAt = createdAt
        self.approvedCorrection = approvedCorrection
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int64.self, forKey: .seq)
        entityType = try c.decode(SyncEntityType.self, forKey: .entityType)
        entityID = try c.decode(String.self, forKey: .entityID)
        operation = try c.decode(SyncOperation.self, forKey: .operation)
        entityVersion = try c.decode(Int.self, forKey: .entityVersion)
        originDeviceID = try c.decode(String.self, forKey: .originDeviceID)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        if originDeviceID == Self.correctionOrigin {
            let hint = try c.decode(ApprovedArticleCorrectionHint.self, forKey: .approvedCorrection)
            guard entityType == .libraryItem, operation == .upsert,
                  UUID(uuidString: entityID) != nil, UUID(uuidString: hint.articleID) != nil,
                  hint.contentVersion >= 2 else {
                throw DecodingError.dataCorruptedError(forKey: .approvedCorrection, in: c,
                                                       debugDescription: "Invalid server correction hint")
            }
            approvedCorrection = hint
        } else {
            // Ordinary entity payloads were never decoded by this consumer.
            // A client-originated payload cannot become a correction hint.
            approvedCorrection = nil
        }
    }
}

public struct SyncPullResponseDTO: Codable, Equatable, Sendable {
    public let resyncRequired: Bool
    public let minValidCursor: Int64
    public let nextCursor: Int64
    public let hasMore: Bool
    public let changes: [SyncPullChangeDTO]

    enum CodingKeys: String, CodingKey {
        case resyncRequired = "resync_required"
        case minValidCursor = "min_valid_cursor"
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
        case changes
    }

    public init(
        resyncRequired: Bool,
        minValidCursor: Int64,
        nextCursor: Int64,
        hasMore: Bool,
        changes: [SyncPullChangeDTO]
    ) {
        self.resyncRequired = resyncRequired
        self.minValidCursor = minValidCursor
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.changes = changes
    }
}

public struct LocalSyncCursorRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable, Identifiable {
    public static let databaseTableName = "local_sync_cursor"

    public var id: String
    public var deviceID: String
    public var lastSyncedCursor: Int64
    public var minValidCursor: Int64
    public var resyncRequired: Bool
    public var lastSyncedAt: Date?
    public var updatedAt: Date

    public init(
        id: String = "singleton",
        deviceID: String,
        lastSyncedCursor: Int64 = 0,
        minValidCursor: Int64 = 0,
        resyncRequired: Bool = false,
        lastSyncedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.deviceID = deviceID
        self.lastSyncedCursor = lastSyncedCursor
        self.minValidCursor = minValidCursor
        self.resyncRequired = resyncRequired
        self.lastSyncedAt = lastSyncedAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Non-Destructive Conflict Resolution

public struct NoteConflictResolution: Equatable, Sendable {
    public let mergedBody: String
    public let hasConflict: Bool
    public let resolvedVersion: Int

    public init(mergedBody: String, hasConflict: Bool, resolvedVersion: Int) {
        self.mergedBody = mergedBody
        self.hasConflict = hasConflict
        self.resolvedVersion = resolvedVersion
    }
}

public struct ProgressConflictResolution: Equatable, Sendable {
    public let locatorID: String?
    public let progressRatio: Double
    public let timestamp: Date

    public init(locatorID: String?, progressRatio: Double, timestamp: Date) {
        self.locatorID = locatorID
        self.progressRatio = progressRatio
        self.timestamp = timestamp
    }
}

/// Deterministic, non-destructive conflict resolver for cross-device sync (Spec 006).
public enum ConflictResolver: Sendable {
    /// Non-destructively merges concurrent edits to a user note so zero user text is ever lost.
    public static func resolveNote(
        localBody: String,
        localBaseVersion: Int,
        remoteBody: String,
        remoteVersion: Int,
        localDeviceLabel: String = "Local",
        remoteDeviceLabel: String = "Remote"
    ) -> NoteConflictResolution {
        let trimmedLocal = localBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRemote = remoteBody.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedLocal == trimmedRemote {
            return NoteConflictResolution(
                mergedBody: remoteBody,
                hasConflict: false,
                resolvedVersion: max(localBaseVersion, remoteVersion)
            )
        }

        if localBaseVersion >= remoteVersion {
            return NoteConflictResolution(
                mergedBody: localBody,
                hasConflict: false,
                resolvedVersion: localBaseVersion + 1
            )
        }

        if trimmedRemote.isEmpty {
            return NoteConflictResolution(
                mergedBody: localBody,
                hasConflict: false,
                resolvedVersion: remoteVersion + 1
            )
        }

        if trimmedLocal.isEmpty {
            return NoteConflictResolution(
                mergedBody: remoteBody,
                hasConflict: false,
                resolvedVersion: remoteVersion
            )
        }

        let merged = """
        \(remoteBody)

        --- Conflict (\(remoteDeviceLabel) vs \(localDeviceLabel)) ---

        \(localBody)
        """
        return NoteConflictResolution(
            mergedBody: merged,
            hasConflict: true,
            resolvedVersion: remoteVersion + 1
        )
    }

    /// Merges local and remote highlights additively by UUID.
    /// Distinct highlights (even on overlapping text ranges) always coexist.
    /// Concurrent note edits on the same highlight ID are preserved non-destructively.
    public static func resolveHighlights(
        local: [HighlightRecord],
        remote: [HighlightRecord],
        localDeviceLabel: String = "Local",
        remoteDeviceLabel: String = "Remote"
    ) -> [HighlightRecord] {
        var byID: [String: HighlightRecord] = [:]
        for item in remote {
            byID[item.id] = item
        }

        for localItem in local {
            guard let remoteItem = byID[localItem.id] else {
                byID[localItem.id] = localItem
                continue
            }

            // Soft-delete tombstone wins if newer or equal version
            if let remoteDeleted = remoteItem.deletedAt,
               localItem.deletedAt == nil,
               remoteDeleted >= localItem.updatedAt
            {
                byID[localItem.id] = remoteItem
                continue
            }
            if let localDeleted = localItem.deletedAt,
               remoteItem.deletedAt == nil,
               localDeleted >= remoteItem.updatedAt
            {
                byID[localItem.id] = localItem
                continue
            }

            let noteMerge = resolveNote(
                localBody: localItem.noteBody,
                localBaseVersion: localItem.version,
                remoteBody: remoteItem.noteBody,
                remoteVersion: remoteItem.version,
                localDeviceLabel: localDeviceLabel,
                remoteDeviceLabel: remoteDeviceLabel
            )

            var winner = localItem.updatedAt >= remoteItem.updatedAt ? localItem : remoteItem
            winner.noteBody = noteMerge.mergedBody
            winner.hasConflict = localItem.hasConflict || remoteItem.hasConflict || noteMerge.hasConflict
            winner.version = max(localItem.version, remoteItem.version, noteMerge.resolvedVersion)
            winner.updatedAt = max(localItem.updatedAt, remoteItem.updatedAt)
            byID[localItem.id] = winner
        }

        return byID.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }

    /// Tombstone-aware set union for tags (add-wins on concurrent add/remove).
    public static func resolveTags(
        localTags: [String],
        remoteTags: [String],
        localRemoved: Set<String> = []
    ) -> [String] {
        let normalizedLocal = Set(LocalLibraryRecord.normalizeTags(localTags))
        let normalizedRemote = Set(LocalLibraryRecord.normalizeTags(remoteTags))
        let normalizedRemoved = Set(LocalLibraryRecord.normalizeTags(Array(localRemoved)))

        let combined = normalizedRemote
            .subtracting(normalizedRemoved)
            .union(normalizedLocal)
        return combined.sorted()
    }

    /// Resolves reading/listening progress: explicit user seek wins by timestamp;
    /// otherwise furthest progress wins to avoid stale background regressions.
    public static func resolveProgress(
        localLocatorID: String?,
        localRatio: Double,
        localTimestamp: Date,
        localExplicitSeek: Bool = false,
        remoteLocatorID: String?,
        remoteRatio: Double,
        remoteTimestamp: Date,
        remoteExplicitSeek: Bool = false
    ) -> ProgressConflictResolution {
        if localExplicitSeek && !remoteExplicitSeek {
            return ProgressConflictResolution(locatorID: localLocatorID, progressRatio: localRatio, timestamp: localTimestamp)
        }
        if remoteExplicitSeek && !localExplicitSeek {
            return ProgressConflictResolution(locatorID: remoteLocatorID, progressRatio: remoteRatio, timestamp: remoteTimestamp)
        }
        if localExplicitSeek && remoteExplicitSeek {
            return localTimestamp >= remoteTimestamp
                ? ProgressConflictResolution(locatorID: localLocatorID, progressRatio: localRatio, timestamp: localTimestamp)
                : ProgressConflictResolution(locatorID: remoteLocatorID, progressRatio: remoteRatio, timestamp: remoteTimestamp)
        }
        if localRatio >= remoteRatio {
            return ProgressConflictResolution(locatorID: localLocatorID, progressRatio: localRatio, timestamp: localTimestamp)
        }
        return ProgressConflictResolution(locatorID: remoteLocatorID, progressRatio: remoteRatio, timestamp: remoteTimestamp)
    }
}

// MARK: - Personal Data Portability Exporter (JSON + Markdown)

public struct PersonalDataExportBundle: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let exportedAt: Date
    public let libraryItems: [LocalLibraryRecord]
    public let highlights: [HighlightRecord]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case exportedAt = "exported_at"
        case libraryItems = "library_items"
        case highlights
    }

    public init(
        schemaVersion: Int = 1,
        exportedAt: Date = Date(),
        libraryItems: [LocalLibraryRecord],
        highlights: [HighlightRecord]
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.libraryItems = libraryItems
        self.highlights = highlights
    }
}

public enum PersonalDataExporter: Sendable {
    /// Exports library items and active highlights/notes as open, formatted JSON.
    public static func exportJSON(
        items: [LocalLibraryRecord],
        highlights: [HighlightRecord],
        exportedAt: Date = Date()
    ) throws -> Data {
        let activeHighlights = highlights.filter { !$0.isDeleted }
        let bundle = PersonalDataExportBundle(
            schemaVersion: 1,
            exportedAt: exportedAt,
            libraryItems: items,
            highlights: activeHighlights
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(bundle)
    }

    /// Exports library items, article notes, and locator-anchored highlights as clean Markdown.
    public static func exportMarkdown(
        items: [LocalLibraryRecord],
        highlights: [HighlightRecord],
        exportedAt: Date = Date()
    ) -> String {
        let activeHighlights = highlights.filter { !$0.isDeleted }
        let highlightsByItem = Dictionary(grouping: activeHighlights, by: \.libraryItemID)

        var lines: [String] = [
            "# ReaderPod Personal Data Export",
            "",
            "- Exported At: \(exportedAt.formatted(.iso8601))",
            "- Articles: \(items.count)",
            "- Highlights & Notes: \(activeHighlights.count)",
            ""
        ]

        for item in items {
            lines.append("## \(item.title)")
            lines.append("")
            lines.append("- URL: \(item.canonicalURL)")
            lines.append("- State: \(item.state)")
            if !item.authorsText.isEmpty {
                lines.append("- Authors: \(item.authorsText)")
            }
            if !item.tags.isEmpty {
                lines.append("- Tags: \(item.tags.map { "#\($0)" }.joined(separator: " "))")
            }
            if !item.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append("")
                lines.append("### Article Note")
                lines.append("")
                lines.append(item.note)
            }

            let itemHighlights = (highlightsByItem[item.id] ?? []).sorted { $0.createdAt < $1.createdAt }
            if !itemHighlights.isEmpty {
                lines.append("")
                lines.append("### Highlights")
                lines.append("")
                for highlight in itemHighlights {
                    lines.append("> \(highlight.quotedText)")
                    lines.append("")
                    lines.append("- Locator: `\(highlight.startLocatorID)` | Color: `\(highlight.color)`")
                    if !highlight.noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lines.append("- Note: \(highlight.noteBody)")
                    }
                    lines.append("")
                }
            } else {
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }
}

// MARK: - EPUB CFI <-> Canonical Locator Bridge (Spec 007)

public struct EPUBLocatorEntry: Codable, Equatable, Hashable, Sendable {
    public let locatorID: String
    public let spineIndex: Int
    public let href: String
    public let cfi: String

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case spineIndex = "spine_index"
        case href
        case cfi
    }

    public init(locatorID: String, spineIndex: Int, href: String, cfi: String) {
        self.locatorID = locatorID
        self.spineIndex = spineIndex
        self.href = href
        self.cfi = cfi
    }
}

/// Bidirectional bridge between EPUB Canonical Fragment Identifiers (`epubcfi(...)`)
/// and ReaderPod's deterministic `epub_v1_*` locator IDs.
public struct EPUBLocatorBridge: Equatable, Sendable {
    public let entries: [EPUBLocatorEntry]
    private let byLocatorID: [String: EPUBLocatorEntry]
    private let byCFI: [String: EPUBLocatorEntry]

    public init(entries: [EPUBLocatorEntry]) {
        self.entries = entries
        var locatorMap: [String: EPUBLocatorEntry] = [:]
        var cfiMap: [String: EPUBLocatorEntry] = [:]
        for entry in entries {
            locatorMap[entry.locatorID] = entry
            cfiMap[Self.normalizeCFI(entry.cfi)] = entry
        }
        self.byLocatorID = locatorMap
        self.byCFI = cfiMap
    }

    public static func makeEPUBLocatorID(spineIndex: Int, blockPosition: Int, plainText: String) -> String {
        let normalized = plainText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let prefix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return String(format: "epub_v1_s%03d_%04d_%@", spineIndex, blockPosition, prefix)
    }

    public static func isValidCFI(_ cfi: String) -> Bool {
        let trimmed = normalizeCFI(cfi)
        guard trimmed.hasPrefix("epubcfi(/"), trimmed.hasSuffix(")") else {
            return false
        }
        let innerStart = trimmed.index(trimmed.startIndex, offsetBy: 8)
        let innerEnd = trimmed.index(before: trimmed.endIndex)
        let inner = trimmed[innerStart..<innerEnd]
        return inner.contains("!") || inner.count >= 2
    }

    public static func normalizeCFI(_ cfi: String) -> String {
        cfi.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func cfi(forLocatorID locatorID: String) -> String? {
        byLocatorID[locatorID]?.cfi
    }

    public func locatorID(forCFI cfi: String) -> String? {
        byCFI[Self.normalizeCFI(cfi)]?.locatorID
    }

    public func entry(forLocatorID locatorID: String) -> EPUBLocatorEntry? {
        byLocatorID[locatorID]
    }

    public func entry(forCFI cfi: String) -> EPUBLocatorEntry? {
        byCFI[Self.normalizeCFI(cfi)]
    }

    /// Resolves an exact CFI match, or falls back to the longest matching spine/DOM prefix
    /// (e.g. a mid-paragraph character offset like `epubcfi(/6/6!/4/2/28/1:42)` matching `epubcfi(/6/6!/4/2/28/1:0)`).
    public func nearestLocatorID(forCFI cfi: String) -> String? {
        let normalized = Self.normalizeCFI(cfi)
        if let exact = byCFI[normalized] {
            return exact.locatorID
        }

        let targetBase = Self.stripCharacterOffset(from: normalized)
        var bestMatch: (entry: EPUBLocatorEntry, matchLength: Int)?

        for entry in entries {
            let candidateBase = Self.stripCharacterOffset(from: Self.normalizeCFI(entry.cfi))
            if targetBase == candidateBase {
                return entry.locatorID
            }
            if targetBase.hasPrefix(candidateBase) {
                let len = candidateBase.count
                if bestMatch == nil || len > bestMatch!.matchLength {
                    bestMatch = (entry, len)
                }
            }
        }
        return bestMatch?.entry.locatorID
    }

    private static func stripCharacterOffset(from cfi: String) -> String {
        guard cfi.hasPrefix("epubcfi("), cfi.hasSuffix(")") else { return cfi }
        let inner = String(cfi.dropFirst(8).dropLast(1))
        if let colonIndex = inner.lastIndex(of: ":") {
            return String(inner[..<colonIndex])
        }
        return inner
    }
}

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

public enum HighlightColor: String, Codable, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { rawValue }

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
    /// Provenance for an existing private recording, never an authorization to synthesize.
    public let provider: String?
    public let operation: String?
    public let model: String?
    public let modelKey: String?
    public let modelRevision: String?
    public let routedVia: String?
    public let visibilityZone: String?
    private let segments: [Segment]?

    // Signed download URLs are transient. Do not retain them in Codable metadata.
    private struct Segment: Codable, Equatable, Sendable {
        let index: Int
        let status: AudioSegmentStatus
        let audioFormat: String
        let durationMS: Int
        let locatorIDs: [String]
        let timestamps: [AudioSegmentTimestamp]

        enum CodingKeys: String, CodingKey {
            case index = "segment_index"
            case status
            case audioFormat = "audio_format"
            case durationMS = "duration_ms"
            case locatorIDs = "locator_ids"
            case timestamps = "timestamp_cues"
        }
    }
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
        case provider, operation, model, segments
        case modelKey = "model_key"
        case modelRevision = "model_revision"
        case routedVia = "routed_via"
        case visibilityZone = "visibility_zone"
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
        self.provider = nil
        self.operation = nil
        self.model = nil
        self.modelKey = nil
        self.modelRevision = nil
        self.routedVia = nil
        self.visibilityZone = nil
        self.segments = nil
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
        self.provider = try container.decodeIfPresent(String.self, forKey: .provider)
        self.operation = try container.decodeIfPresent(String.self, forKey: .operation)
        self.model = try container.decodeIfPresent(String.self, forKey: .model)
        self.modelKey = try container.decodeIfPresent(String.self, forKey: .modelKey)
        self.modelRevision = try container.decodeIfPresent(String.self, forKey: .modelRevision)
        self.routedVia = try container.decodeIfPresent(String.self, forKey: .routedVia)
        self.visibilityZone = try container.decodeIfPresent(String.self, forKey: .visibilityZone)
        let top = try container.decodeIfPresent([AudioSegmentTimestamp].self, forKey: .timestamps)
        let named = providerName?.hasPrefix("runpod") == true || provider == "runpod"
            || modelKey != nil || modelRevision != nil || routedVia == "runpod_serverless"
        let segments = try container.decodeIfPresent([Segment].self, forKey: .segments)
        self.segments = segments
        let cues = Self.timeline(segments ?? [])
        self.timestamps = top ?? cues ?? []
        if named {
            guard let pin = SpeechModelRegistry.fallback.models.first(where: { $0.key == modelKey }),
                  pin.operation == .tts, operation == "tts",
                  pin.provider == provider, routedVia == "runpod_serverless",
                  pin.modelID == model, pin.revision == modelRevision,
                  providerName == Self.accountingHandle(for: pin.key),
                  pin.voices.contains(where: { $0.id == voiceID && $0.language == language }),
                  visibilityZone == "private", contentVersion > 0,
                  let segments, !segments.isEmpty, segments.count == totalSegments,
                  segments.enumerated().allSatisfy({ $0.offset == $0.element.index && $0.element.audioFormat == "mp3" }),
                  segments.filter({ $0.status == .ready }).count == readySegments,
                  let cues, timestamps == cues,
                  status != .ready || (readySegments == totalSegments && !cues.isEmpty
                    && cues.last?.endMS == totalDurationMS)
            else {
                throw DecodingError.dataCorruptedError(
                    forKey: .modelKey, in: container, debugDescription: "Unverified private voice recording."
                )
            }
        }
    }

    private static func accountingHandle(for key: String) -> String? {
        switch key {
        case "runpod.tts.ming-3.0-tts-0.5b": "runpod_ming3_05_named"
        case "runpod.tts.qwen3-tts-12hz-1.7b-customvoice": "runpod_qwen3_17_customvoice"
        default: nil
        }
    }

    private static func timeline(_ segments: [Segment]) -> [AudioSegmentTimestamp]? {
        var offset = 0
        var combined: [AudioSegmentTimestamp] = []
        for (index, segment) in segments.enumerated() {
            guard segment.index == index else { return nil }
            guard segment.status == .ready else { break }
            guard segment.durationMS > 0, offset <= Int.max - segment.durationMS,
                  !segment.timestamps.isEmpty,
                  segment.timestamps.map({ $0.locatorID }) == segment.locatorIDs else { return nil }
            var previous = 0
            for cue in segment.timestamps {
                guard !cue.locatorID.isEmpty, previous <= cue.startMS, cue.startMS < cue.endMS,
                      cue.endMS <= segment.durationMS else { return nil }
                combined.append(.init(
                    locatorID: cue.locatorID, startMS: offset + cue.startMS, endMS: offset + cue.endMS
                ))
                previous = cue.endMS
            }
            offset += segment.durationMS
        }
        return combined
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

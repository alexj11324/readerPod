import CryptoKit
import Foundation

public enum SourceType: String, Codable, Sendable {
    case web
    case xPost = "x_post"
    case xArticle = "x_article"
    case wechat
    case youtube
    case podcast
}

public enum AccessState: String, Codable, Sendable {
    case publicFull = "public_full"
    case authorizedFull = "authorized_full"
    case paywallPreview = "paywall_preview"
    case partialExtraction = "partial_extraction"
    case fetchFailed = "fetch_failed"
    case unsupportedFormat = "unsupported_format"
}

public enum LibraryState: String, Codable, Sendable {
    case inbox
    case queue
    case archive
}

public struct ContentBlock: Codable, Equatable, Sendable, Identifiable {
    public var id: String { locatorID }
    public let locatorID: String
    public let position: Int
    public let blockType: String
    public let level: Int?
    public let plainText: String
    public let mediaRef: String?

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case position
        case blockType = "block_type"
        case level
        case plainText = "plain_text"
        case mediaRef = "media_ref"
    }

    public init(
        locatorID: String,
        position: Int,
        blockType: String,
        level: Int? = nil,
        plainText: String,
        mediaRef: String? = nil
    ) {
        self.locatorID = locatorID
        self.position = position
        self.blockType = blockType
        self.level = level
        self.plainText = plainText
        self.mediaRef = mediaRef
    }
}

public struct TranscriptSegment: Codable, Equatable, Sendable, Identifiable {
    public var id: String { locatorID }
    public let locatorID: String
    public let startMS: Int
    public let endMS: Int
    public let speaker: String?
    public let text: String

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case startMS = "start_ms"
        case endMS = "end_ms"
        case speaker
        case text
    }
}

public enum LocatorBuilder {
    public static func blockLocator(position: Int, plainText: String) -> String {
        let normalized = plainText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let prefix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return String(format: "blk_v1_%04d_%@", position, prefix)
    }

    public static func transcriptLocator(position: Int, startMS: Int, text: String) -> String {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let payload = "\(startMS):\(normalized)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        let prefix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return String(format: "trn_v1_%04d_%@", position, prefix)
    }
}

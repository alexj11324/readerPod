import Foundation

public struct VercelUICitation: Equatable, Sendable {
    public let locatorID: String
    public let quotedText: String

    public init(locatorID: String, quotedText: String) {
        self.locatorID = locatorID
        self.quotedText = quotedText
    }
}

public enum VercelUIMessageStreamEvent: Equatable, Sendable {
    case start(messageID: String?)
    case textStart(id: String)
    case textDelta(id: String, delta: String)
    case textEnd(id: String)
    case sourceURL(sourceID: String, url: String, title: String?)
    case dataCitations([VercelUICitation])
    case dataFollowUps([String])
    case error(String)
    case finish(finishReason: String?)
    case abort(reason: String?)
    case done
    case unsupported(type: String)
}

/// Incremental pure-Swift decoder for Vercel AI SDK UI Message Stream v1.
/// It consumes byte-level SSE through `SSEEventParser` and decodes the typed JSON chunks
/// without any JavaScript dependency or marker/regex extraction.
public struct VercelUIMessageStreamDecoder: Sendable {
    private var parser = SSEEventParser()

    public init() {}

    public mutating func feed(_ byte: UInt8) -> [VercelUIMessageStreamEvent] {
        guard let frame = parser.feed(byte), let event = Self.decode(frame) else {
            return []
        }
        return [event]
    }

    public mutating func feed<S: Sequence>(_ bytes: S) -> [VercelUIMessageStreamEvent] where S.Element == UInt8 {
        parser.feed(bytes).compactMap(Self.decode)
    }

    public mutating func finish() -> [VercelUIMessageStreamEvent] {
        parser.finish().compactMap(Self.decode)
    }

    public static func decode(_ frame: SSEEvent) -> VercelUIMessageStreamEvent? {
        let data = frame.data.trimmingCharacters(in: .whitespacesAndNewlines)
        if data == "[DONE]" { return .done }
        guard let rawData = data.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: rawData),
              let object = json.objectValue,
              let type = object["type"]?.stringValue else {
            return nil
        }

        switch type {
        case "start":
            return .start(messageID: object["messageId"]?.stringValue)
        case "text-start":
            guard let id = object["id"]?.stringValue else { return nil }
            return .textStart(id: id)
        case "text-delta":
            guard let id = object["id"]?.stringValue,
                  let delta = object["delta"]?.stringValue else { return nil }
            return .textDelta(id: id, delta: delta)
        case "text-end":
            guard let id = object["id"]?.stringValue else { return nil }
            return .textEnd(id: id)
        case "source-url":
            guard let sourceID = object["sourceId"]?.stringValue,
                  let url = object["url"]?.stringValue else { return nil }
            return .sourceURL(sourceID: sourceID, url: url, title: object["title"]?.stringValue)
        case "data-citations":
            guard let entries = object["data"]?.arrayValue else { return nil }
            let citations = entries.compactMap { entry -> VercelUICitation? in
                guard let citation = entry.objectValue,
                      let locatorID = citation["locator_id"]?.stringValue ?? citation["locatorId"]?.stringValue,
                      let quotedText = citation["quoted_text"]?.stringValue ?? citation["quotedText"]?.stringValue else {
                    return nil
                }
                return VercelUICitation(locatorID: locatorID, quotedText: quotedText)
            }
            return .dataCitations(citations)
        case "data-follow-ups":
            guard let entries = object["data"]?.arrayValue else { return nil }
            return .dataFollowUps(entries.compactMap(\.stringValue))
        case "error":
            return .error(
                object["errorText"]?.stringValue
                    ?? String(localized: "Unknown stream error", bundle: .module, comment: "Fallback error message for AI response streaming")
            )
        case "finish":
            return .finish(finishReason: object["finishReason"]?.stringValue)
        case "abort":
            return .abort(reason: object["reason"]?.stringValue)
        default:
            return .unsupported(type: type)
        }
    }
}

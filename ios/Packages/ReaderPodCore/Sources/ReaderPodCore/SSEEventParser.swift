import Foundation

/// A single decoded Server-Sent Events (SSE) frame per WHATWG HTML §9.2.6.
public struct SSEEvent: Equatable, Sendable {
    public let event: String?
    public let data: String
    public let id: String?
    public let retryMilliseconds: Int?

    public var effectiveEventName: String {
        event ?? "message"
    }

    public init(
        event: String? = nil,
        data: String,
        id: String? = nil,
        retryMilliseconds: Int? = nil
    ) {
        self.event = event
        self.data = data
        self.id = id
        self.retryMilliseconds = retryMilliseconds
    }
}

/// Incremental, byte-level Server-Sent Events parser that preserves empty-line event boundaries
/// (avoiding Foundation's `AsyncLineSequence` empty-line omission) and safely buffers raw UTF-8
/// bytes until newline terminators so multi-byte CJK/emoji sequences split across chunk boundaries
/// never corrupt.
public struct SSEEventParser: Sendable {
    private var lineBuffer: [UInt8] = []
    private var sawCR: Bool = false
    private var hasProcessedFirstLine: Bool = false
    private var currentEvent: String?
    private var dataLines: [String] = []
    private var lastEventID: String?
    private var currentRetryMilliseconds: Int?

    public init() {}

    /// Feeds a single raw byte from a stream and returns a completed `SSEEvent` when an event
    /// boundary (blank line) is reached.
    public mutating func feed(_ byte: UInt8) -> SSEEvent? {
        if byte == 0x0A { // LF (\n)
            if sawCR {
                sawCR = false
                return nil
            }
            return processCurrentLine()
        }
        if byte == 0x0D { // CR (\r)
            sawCR = true
            return processCurrentLine()
        }
        sawCR = false
        lineBuffer.append(byte)
        return nil
    }

    /// Feeds a chunk of raw bytes and returns all completed `SSEEvent`s framed within the chunk.
    public mutating func feed<S: Sequence>(_ bytes: S) -> [SSEEvent] where S.Element == UInt8 {
        var events: [SSEEvent] = []
        for byte in bytes {
            if let event = feed(byte) {
                events.append(event)
            }
        }
        return events
    }

    /// Flushes any trailing unterminated line and pending event data upon stream EOF.
    public mutating func finish() -> [SSEEvent] {
        var events: [SSEEvent] = []
        sawCR = false
        if !lineBuffer.isEmpty, let event = processCurrentLine() {
            events.append(event)
        }
        if let trailing = dispatchPendingEvent() {
            events.append(trailing)
        }
        return events
    }

    private mutating func processCurrentLine() -> SSEEvent? {
        if !hasProcessedFirstLine {
            hasProcessedFirstLine = true
            if lineBuffer.count >= 3,
               lineBuffer[0] == 0xEF,
               lineBuffer[1] == 0xBB,
               lineBuffer[2] == 0xBF {
                lineBuffer.removeFirst(3)
            }
        }

        if lineBuffer.isEmpty {
            return dispatchPendingEvent()
        }

        let line = String(decoding: lineBuffer, as: UTF8.self)
        lineBuffer.removeAll(keepingCapacity: true)

        // Comment line (starts with ":")
        if line.hasPrefix(":") {
            return nil
        }

        let field: Substring
        var value: Substring
        if let colonIdx = line.firstIndex(of: ":") {
            field = line[..<colonIdx]
            value = line[line.index(after: colonIdx)...]
            if value.first == " " {
                value = value.dropFirst()
            }
        } else {
            field = line[...]
            value = ""
        }

        switch field {
        case "event":
            currentEvent = String(value)
        case "data":
            dataLines.append(String(value))
        case "id":
            if !value.contains("\0") {
                lastEventID = String(value)
            }
        case "retry":
            if let ms = Int(value), ms >= 0 {
                currentRetryMilliseconds = ms
            }
        default:
            break
        }
        return nil
    }

    private mutating func dispatchPendingEvent() -> SSEEvent? {
        guard !dataLines.isEmpty else {
            currentEvent = nil
            currentRetryMilliseconds = nil
            return nil
        }
        let event = SSEEvent(
            event: currentEvent,
            data: dataLines.joined(separator: "\n"),
            id: lastEventID,
            retryMilliseconds: currentRetryMilliseconds
        )
        currentEvent = nil
        dataLines.removeAll(keepingCapacity: true)
        currentRetryMilliseconds = nil
        return event
    }
}

import Foundation
import Testing
@testable import ReaderPodCore

@Suite("VercelUIMessageStreamDecoder Tests")
struct VercelUIMessageStreamDecoderTests {
    @Test("Decodes UI Message Stream v1 text, data parts, finish, and DONE across one-byte splits")
    func decodesStructuredStreamAcrossOneByteSplits() {
        let raw = """
        data: {"type":"start","messageId":"msg-1"}

        data: {"type":"text-start","id":"folio-answer"}

        data: {"type":"text-delta","id":"folio-answer","delta":"核心"}

        data: {"type":"text-delta","id":"folio-answer","delta":"结论。"}

        data: {"type":"text-end","id":"folio-answer"}

        data: {"type":"data-citations","data":[{"locator_id":"s1","quoted_text":"Subsea cables carry 99% of traffic."}]}

        data: {"type":"data-follow-ups","data":["光缆断裂如何修复？","卫星网络能否替代？"]}

        data: {"type":"finish","finishReason":"stop"}

        data: [DONE]

        """
        var decoder = VercelUIMessageStreamDecoder()
        var events: [VercelUIMessageStreamEvent] = []
        for byte in raw.utf8 {
            events.append(contentsOf: decoder.feed(byte))
        }
        events.append(contentsOf: decoder.finish())

        #expect(events.count == 9)
        #expect(events[0] == .start(messageID: "msg-1"))
        #expect(events[1] == .textStart(id: "folio-answer"))
        #expect(events[2] == .textDelta(id: "folio-answer", delta: "核心"))
        #expect(events[3] == .textDelta(id: "folio-answer", delta: "结论。"))
        #expect(events[4] == .textEnd(id: "folio-answer"))
        #expect(events[5] == .dataCitations([
            VercelUICitation(locatorID: "s1", quotedText: "Subsea cables carry 99% of traffic.")
        ]))
        #expect(events[6] == .dataFollowUps(["光缆断裂如何修复？", "卫星网络能否替代？"]))
        #expect(events[7] == .finish(finishReason: "stop"))
        #expect(events[8] == .done)
    }

    @Test("Decodes source-url, error, abort, and ignores unsupported parts without failing the stream")
    func decodesSourcesErrorsAndUnsupportedParts() {
        let frames = [
            SSEEvent(data: #"{"type":"source-url","sourceId":"src-1","url":"https://example.com/context","title":"Context"}"#),
            SSEEvent(data: #"{"type":"error","errorText":"provider failed"}"#),
            SSEEvent(data: #"{"type":"abort","reason":"client disconnected"}"#),
            SSEEvent(data: #"{"type":"message-metadata","messageMetadata":{"provider_model":"test"}}"#),
        ]

        #expect(VercelUIMessageStreamDecoder.decode(frames[0]) == .sourceURL(
            sourceID: "src-1",
            url: "https://example.com/context",
            title: "Context"
        ))
        #expect(VercelUIMessageStreamDecoder.decode(frames[1]) == .error("provider failed"))
        #expect(VercelUIMessageStreamDecoder.decode(frames[2]) == .abort(reason: "client disconnected"))
        #expect(VercelUIMessageStreamDecoder.decode(frames[3]) == .unsupported(type: "message-metadata"))
    }
}

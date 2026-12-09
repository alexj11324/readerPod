import Foundation
import os
import Testing
@testable import ReaderPodCore

private final class SSEStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, [Data])

    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host.lowercased()] = handler }
    }

    static func unregister(host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host.lowercased()) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host?.lowercased(),
              let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        do {
            let (response, chunks) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeSSEStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [SSEStubURLProtocol.self]
    return URLSession(configuration: config)
}

@Suite("SSEEventParser & ResilientHTTPClient Streaming Tests")
struct SSEEventParserTests {

    @Test("Parses named delta, block, and done SSE events separated by blank lines")
    func parsesNamedDeltaBlockDoneEvents() {
        let raw = """
        event: delta
        data: {"locator_id":"blk-1","translated_text":"你好"}

        event: block
        data: {"locator_id":"blk-1","translated_text":"你好，世界。","cached":false}

        event: done
        data: {"validated_count":1,"cache_hits":0,"cache_misses":1}

        """

        var parser = SSEEventParser()
        var events = parser.feed(Data(raw.utf8))
        events.append(contentsOf: parser.finish())

        #expect(events.count == 3)
        #expect(events[0] == SSEEvent(
            event: "delta",
            data: #"{"locator_id":"blk-1","translated_text":"你好"}"#
        ))
        #expect(events[1] == SSEEvent(
            event: "block",
            data: #"{"locator_id":"blk-1","translated_text":"你好，世界。","cached":false}"#
        ))
        #expect(events[2] == SSEEvent(
            event: "done",
            data: #"{"validated_count":1,"cache_hits":0,"cache_misses":1}"#
        ))
    }

    @Test("Parses data-only SSE frames emitted by Cloudflare Edge Worker")
    func parsesDataOnlyWorkerFrames() {
        let raw =
            "data: {\"type\":\"delta\",\"locator_id\":\"b0\",\"translated_text\":\"编程\"}\n\n"
            + "data: {\"type\":\"block\",\"locator_id\":\"b0\",\"translated_text\":\"编程在代码之前就已经存在。\"}\n\n"
            + "data: {\"type\":\"done\",\"validated_count\":1}\n\n"

        var parser = SSEEventParser()
        let events = parser.feed(Array(raw.utf8)) + parser.finish()

        #expect(events.count == 3)
        #expect(events[0].event == nil)
        #expect(events[0].effectiveEventName == "message")
        #expect(events[0].data.contains(#""type":"delta""#))
        #expect(events[1].data.contains("编程在代码之前就已经存在。"))
        #expect(events[2].data.contains(#""type":"done""#))
    }

    @Test("Preserves split multi-byte UTF-8 CJK and emoji characters across arbitrary 1-byte and 2-byte chunks")
    func handlesSplitMultiByteUTF8AcrossChunkBoundaries() {
        let chineseLine = "简体中文长文翻译测试：「人工智能」——2026年🚀✨"
        let payload = "event: delta\ndata: {\"locator_id\":\"blk-utf8\",\"translated_text\":\"\(chineseLine)\"}\n\n"
            + "event: block\ndata: {\"locator_id\":\"blk-utf8\",\"translated_text\":\"\(chineseLine)完成\"}\n\n"
        let bytes = Array(payload.utf8)

        // Feed 1 byte at a time (worst-case split inside every 3-byte Hanzi and 4-byte emoji)
        var oneByteParser = SSEEventParser()
        var oneByteEvents: [SSEEvent] = []
        for byte in bytes {
            if let event = oneByteParser.feed(byte) {
                oneByteEvents.append(event)
            }
        }
        oneByteEvents.append(contentsOf: oneByteParser.finish())

        #expect(oneByteEvents.count == 2)
        #expect(oneByteEvents[0].event == "delta")
        #expect(oneByteEvents[0].data.contains(chineseLine))
        #expect(!oneByteEvents[0].data.contains("\u{FFFD}"))
        #expect(oneByteEvents[1].event == "block")
        #expect(oneByteEvents[1].data.contains("\(chineseLine)完成"))
        #expect(!oneByteEvents[1].data.contains("\u{FFFD}"))

        // Feed 2-byte chunks (guarantees 3-byte CJK scalars straddle chunk boundaries)
        var twoByteParser = SSEEventParser()
        var twoByteEvents: [SSEEvent] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 2, bytes.count)
            twoByteEvents.append(contentsOf: twoByteParser.feed(bytes[offset..<end]))
            offset = end
        }
        twoByteEvents.append(contentsOf: twoByteParser.finish())

        #expect(twoByteEvents == oneByteEvents)
    }

    @Test("Handles CRLF, comments, UTF-8 BOM, multi-line data, id/retry, and EOF flush without trailing blank line")
    func handlesFullSSEFramingEdgeCases() {
        var bytes: [UInt8] = [0xEF, 0xBB, 0xBF] // UTF-8 BOM
        let body =
            ": heartbeat comment\r\n"
            + "id: evt-42\r\n"
            + "retry: 3000\r\n"
            + "event: block\r\n"
            + "data: line one\r\n"
            + "data:  line two with leading space\r\n"
            + "\r\n"
            + "event: done\r\n"
            + "data: {\"ok\":true}" // No trailing newline or blank line at EOF
        bytes.append(contentsOf: body.utf8)

        var parser = SSEEventParser()
        let streamed = parser.feed(bytes)
        #expect(streamed.count == 1)
        #expect(streamed[0] == SSEEvent(
            event: "block",
            data: "line one\n line two with leading space",
            id: "evt-42",
            retryMilliseconds: 3000
        ))

        let trailing = parser.finish()
        #expect(trailing.count == 1)
        #expect(trailing[0] == SSEEvent(
            event: "done",
            data: #"{"ok":true}"#,
            id: "evt-42",
            retryMilliseconds: nil
        ))
        // Second finish() must not duplicate events
        #expect(parser.finish().isEmpty)
    }

    @Test("Streams chunked SSE over ResilientHTTPClient.bytes(for:) preserving blank-line boundaries and split CJK")
    func streamsChunkedSSEThroughResilientHTTPClientBytes() async throws {
        let host = "sse-stream.readerpod.test"
        let url = URL(string: "https://\(host)/v1/translations/blocks/stream")!

        let fullPayload =
            "event: delta\ndata: {\"type\":\"delta\",\"locator_id\":\"b1\",\"translated_text\":\"实时流式\"}\n\n"
            + "event: block\ndata: {\"type\":\"block\",\"locator_id\":\"b1\",\"translated_text\":\"实时流式翻译已完成。\"}\n\n"
            + "event: done\ndata: {\"type\":\"done\",\"validated_count\":1}\n\n"
        let allBytes = Array(fullPayload.utf8)
        // Slice into awkward 5-byte chunks so multi-byte CJK scalars and `\n\n` split across chunks
        let chunks: [Data] = stride(from: 0, to: allBytes.count, by: 5).map { idx in
            let end = min(idx + 5, allBytes.count)
            return Data(allBytes[idx..<end])
        }

        SSEStubURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url ?? url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream; charset=utf-8"]
            )!
            return (response, chunks)
        }
        defer { SSEStubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(transport: makeSSEStubSession())
        let (asyncBytes, response) = try await client.bytes(for: URLRequest(url: url))
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)

        var parser = SSEEventParser()
        var received: [SSEEvent] = []
        for try await byte in asyncBytes {
            if let event = parser.feed(byte) {
                received.append(event)
            }
        }
        received.append(contentsOf: parser.finish())

        #expect(received.count == 3)
        #expect(received[0].event == "delta")
        #expect(received[0].data.contains("实时流式"))
        #expect(received[1].event == "block")
        #expect(received[1].data.contains("实时流式翻译已完成。"))
        #expect(received[2].event == "done")
    }

    @Test("ResilientHTTPClient.bytes(for:) respects per-host circuit breaker without tripping on cancellation")
    func bytesRespectsCircuitBreakerAndCancellation() async {
        let host = "sse-breaker.readerpod.test"
        let url = URL(string: "https://\(host)/v1/translations/blocks/stream")!
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)

        SSEStubURLProtocol.register(host: host) { request in
            attempts.withLock { $0 += 1 }
            let response = HTTPURLResponse(
                url: request.url ?? url,
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain"]
            )!
            return (response, [Data("unavailable".utf8)])
        }
        defer { SSEStubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                circuitBreakerFailureThreshold: 1,
                circuitBreakerCooldownSeconds: 30
            ),
            transport: makeSSEStubSession()
        )

        // Cancelled task before bytes(for:) throws CancellationError and must NOT trip breaker
        let cancelledTask = Task {
            try await withTaskCancellationHandler {
                try await Task.sleep(for: .milliseconds(20))
                return try await client.bytes(for: URLRequest(url: url))
            } onCancel: {}
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(attempts.withLock { $0 } == 0)

        // First 503 trips the circuit breaker (threshold = 1)
        do {
            let (_, response) = try await client.bytes(for: URLRequest(url: url))
            #expect((response as? HTTPURLResponse)?.statusCode == 503)
        } catch {
            Issue.record("Expected 503 response, got error: \(error)")
        }
        #expect(attempts.withLock { $0 } == 1)

        // Subsequent bytes(for:) fails fast with circuitBreakerOpen
        do {
            _ = try await client.bytes(for: URLRequest(url: url))
            Issue.record("Expected circuitBreakerOpen")
        } catch let error as ResilientHTTPClientError {
            if case .circuitBreakerOpen(let failedHost, _) = error {
                #expect(failedHost == host)
            } else {
                Issue.record("Expected circuitBreakerOpen, got \(error)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(attempts.withLock { $0 } == 1)

        // Unrelated service on the same host (/v1/reader-audio/audio/synthesize) MUST remain unblocked
        let ttsURL = URL(string: "https://\(host)/v1/reader-audio/audio/synthesize")!
        do {
            let (_, ttsResp) = try await client.bytes(for: URLRequest(url: ttsURL))
            #expect((ttsResp as? HTTPURLResponse)?.statusCode == 503)
        } catch {
            Issue.record("Expected /v1/reader-audio/audio/synthesize to bypass /v1/translations breaker, got \(error)")
        }
        #expect(attempts.withLock { $0 } == 2)
    }
}

import Foundation
import os
import Testing
@testable import ReaderPodCore

/// A fully local URLProtocol for both wire formats. Catch every request so a
/// broken fixture cannot fall through to a provider or the configured account.
private final class TimingProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        let sse: Bool
        let data: Data
    }

    static let fixtures = OSAllocatedUnfairLock<[String: Reply]>(initialState: [:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              url.host == "transcript.invalid",
              let reply = Self.fixtures.withLock({ $0[url.lastPathComponent] }),
              let response = HTTPURLResponse(
                  url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": reply.sse ? "text/event-stream" : "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Cloud transcription timing integrity")
struct CloudSTTVerifiedTimingTests {
    private func read(
        _ body: String, sse: Bool = false,
        onSegment: (@MainActor @Sendable (CloudSTTSegment) -> Void)? = nil
    ) async -> Result<CloudSTTResult, CloudSTTError> {
        let id = UUID().uuidString
        TimingProtocol.fixtures.withLock { $0[id] = .init(sse: sse, data: Data(body.utf8)) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimingProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            _ = TimingProtocol.fixtures.withLock { $0.removeValue(forKey: id) }
        }
        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(maxRetries: 0, jitterFactor: 0),
            transport: session, streamingSession: session, sleeper: { _ in }
        )
        return await CloudSTTClient.transcribeStream(
            endpointURL: URL(string: "https://transcript.invalid/\(id)")!,
            audioURL: URL(string: "https://audio.invalid/synthetic.mp3")!,
            subject: .init(itemID: UUID(), articleID: UUID(), version: 1),
            bearerToken: "offline-test", httpClient: client, onSegment: onSegment
        )
    }

    @Test func malformedRowsCannotBecomePointCues() {
        for row in [
            #"{"end_ms":3,"text":"a"}"#,
            #"{"start_ms":2,"text":"a"}"#,
            #"{"start_ms":null,"end_ms":3,"text":"a"}"#,
            #"{"start_ms":true,"end_ms":3,"text":"a"}"#,
            #"{"start_ms":1.25,"end_ms":3,"text":"a"}"#,
            #"{"start_ms":-1,"end_ms":3,"text":"a"}"#,
            #"{"start_ms":3,"end_ms":2,"text":"a"}"#,
            #"{"start_ms":0,"end_ms":1,"text":"  "}"#,
            #"{"start_ms":0,"end_ms":1}"#,
        ] {
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(CloudSTTSegment.self, from: Data(row.utf8))
            }
        }
    }

    @Test func concurrentSpeakersAndExactBoundaryPointsSurviveBothTransports() async throws {
        let a = #"{"start_ms":0,"end_ms":900,"text":"Hello","speaker":"Speaker 1"}"#
        let b = #"{"start_ms":200,"end_ms":500,"text":"你好","speaker":"Speaker 2"}"#
        let c = #"{"start_ms":200,"end_ms":800,"text":"Welcome"}"#
        let d = #"{"start_ms":1000,"end_ms":1000,"text":"！"}"#
        let rows = [a,b,c,d]
        let done = #"{"type":"done","duration_seconds":1,"segments":[\#(rows.joined(separator: ","))]}"#
        let draft = rows.enumerated().map { index, text in
            "data: {\"type\":\"segment\",\"index\":\(index),\"total\":4,\"segment\":\(text)}\n\n"
        }.joined()
        let json = try await read(done).get()
        let callbacks = OSAllocatedUnfairLock<[CloudSTTSegment]>(initialState: [])
        let sse = try await read(draft + "data: \(done)\n\n", sse: true) { row in
            callbacks.withLock { $0.append(row) }
        }.get()
        #expect(json == sse)
        #expect(json.segments.map(\.startMS) == [0, 200, 200, 1000])
        #expect(json.segments.map(\.endMS) == [900, 500, 800, 1000])
        #expect(json.segments[1].speaker == "Speaker 2")
        #expect(json.segments[2].speaker == nil)
        let emitted = callbacks.withLock { $0 }
        #expect(emitted == json.segments)
    }

    @Test func invalidTerminalTimelineDoesNotEmitOrBecomePlainText() async {
        let row = #"{"start_ms":500,"end_ms":900,"text":"a"}"#
        for invalid in [
            #""segments":[{"text":"bad"}]"#,
            #""segments":null"#,
            #""segments":[\#(row),{"start_ms":499,"end_ms":1000,"text":"b"}]"#,
            #""duration_seconds":0.899,"segments":[\#(row)]"#,
            #""duration_seconds":-0.001"#,
            #""duration_seconds":1e250"#,
        ] {
            let body = #"{"type":"done","text":"not a fallback",\#(invalid)}"#
            let count = OSAllocatedUnfairLock<Int>(initialState: 0)
            for sse in [false, true] {
                let response = await read(sse ? "data: \(body)\n\n" : body, sse: sse) { _ in
                    count.withLock { $0 += 1 }
                }
                if case .success = response { Issue.record("Malformed timeline accepted") }
            }
            let total = count.withLock { $0 }
            #expect(total == 0)
        }
    }

    @Test func validUntimedTextRemainsUntimed() async throws {
        for body in [
            #"{"type":"done","text":"Untimed"}"#,
            #"{"type":"done","text":"Untimed","segments":[],"duration_seconds":null}"#,
        ] {
            let json = try await read(body).get()
            let sse = try await read("data: \(body)\n\n", sse: true).get()
            #expect(json == sse)
            #expect(json.text == "Untimed")
            #expect(json.segments.isEmpty)
            #expect(json.durationSeconds == nil)
        }
    }

    @Test func draftOrderingCountOrTerminalMismatchCannotFinalize() async {
        let a = #"{"start_ms":200,"end_ms":500,"text":"first"}"#
        let b = #"{"start_ms":180,"end_ms":650,"text":"second"}"#
        let first = "data: {\"type\":\"segment\",\"index\":0,\"total\":1,\"segment\":\(a)}\n\n"
        let done = "data: {\"type\":\"done\",\"segments\":[\(a)]}\n\n"
        for wire in [
            "data: {\"type\":\"segment\"}\n\n" + done,
            first + first + done,
            first.replacingOccurrences(of: "\"total\":1", with: "\"total\":2") + done,
            first.replacingOccurrences(of: "\"index\":0", with: "\"index\":1") + done,
            first + "data: {\"type\":\"done\",\"segments\":[\(b)]}\n\n",
            first + "data: {\"type\":\"done\",\"text\":\"stale\"}\n\n",
            "data: {\"type\":\"segment\",\"segment\":\(a)}\n\ndata: {\"type\":\"segment\",\"segment\":\(b)}\n\n" +
                "data: {\"type\":\"done\",\"segments\":[\(a),\(b)]}\n\n",
        ] {
            let response = await read(wire, sse: true)
            #expect(response == .failure(.networkFailed))
        }
    }
}

import Foundation
import os
import Testing
@testable import ReaderPodCore

private let scopedSTTSubject = CloudSTTClient.Subject(itemID: UUID(), articleID: UUID(), version: 7)

private final class CloudSTTStubURLProtocol: URLProtocol, @unchecked Sendable {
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

private func makeCloudSTTStubClient() -> ResilientHTTPClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CloudSTTStubURLProtocol.self]
    let session = URLSession(configuration: config)
    return ResilientHTTPClient(
        configuration: ResilientHTTPClientConfiguration(maxRetries: 0, jitterFactor: 0),
        transport: session,
        streamingSession: session,
        sleeper: { _ in }
    )
}

private func makeSTTHTTPResponse(
    url: URL,
    statusCode: Int,
    contentType: String
) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": contentType]
    )!
}

@Suite("CloudSTTClient Streaming & Error Tests")
struct CloudSTTClientTests {

    @Test("An interrupted transcript is a preview, never a completed recording")
    func rejectsUnverifiedTranscript() async {
        let host = "stt-interrupted.readerpod.test"
        let endpoint = URL(string: "https://\(host)/v1/reader-audio/audio/transcribe")!
        let source = URL(string: "https://cdn.example.com/episode.mp3")!
        let preview = #"data: {"type":"segment","index":0,"total":2,"segment":{"start_ms":1,"end_ms":900,"text":"Draft"}}"# + "\n\n"
        let done = #"data: {"type":"done","text":"Draft","provider":"stub","model":"fixture"}"# + "\n\n"
        let interrupted = [
            preview, preview + "data: [DONE]\n\n", preview + "data: {\"type\":\"done\"",
            preview + done + done, preview + done + preview, "data: {\"type\":\"heartbeat\"}\n\n"
        ]
        defer { CloudSTTStubURLProtocol.unregister(host: host) }
        for (i, frames) in interrupted.enumerated() {
            let previews = OSAllocatedUnfairLock<[String]>(initialState: [])
            CloudSTTStubURLProtocol.register(host: host) { _ in
                let response = makeSTTHTTPResponse(url: endpoint, statusCode: 200, contentType: "text/event-stream")
                return (response, [Data(frames.utf8)])
            }
            let result = await CloudSTTClient.transcribeStream(
                endpointURL: endpoint, audioURL: source, subject: scopedSTTSubject, bearerToken: "synthetic", httpClient: makeCloudSTTStubClient(),
                onSegment: { segment in previews.withLock { $0.append(segment.text) } }
            )
            #expect(result == .failure(.networkFailed), "Unexpected terminal outcome for interrupted frame \(i)")
            #expect(previews.withLock { $0 } == (frames.hasPrefix(preview) ? ["Draft"] : []))
        }
    }

    @Test("Streams progressive status, heartbeat, segment, and done SSE frames")
    func streamsProgressiveSSEFrames() async {
        let host = "stt-sse.readerpod.test"
        let endpoint = URL(string: "https://\(host)/v1/reader-audio/audio/transcribe")!
        let audioURL = URL(string: "https://cdn.example.com/episode.mp3")!
        let capturedAccept = OSAllocatedUnfairLock<String?>(initialState: nil)
        let capturedAuth = OSAllocatedUnfairLock<String?>(initialState: nil)

        let sseFrames = [
            "data: {\"type\":\"status\",\"stage\":\"downloading\",\"message\":\"Fetching episode audio…\"}\n\n",
            "data: {\"type\":\"status\",\"stage\":\"transcribing\",\"message\":\"Transcribing with Fish Audio…\",\"audio_bytes\":1024}\n\n",
            "data: {\"type\":\"heartbeat\",\"stage\":\"transcribing\",\"elapsed_seconds\":5.0}\n\n",
            "data: {\"type\":\"segment\",\"index\":0,\"total\":2,\"segment\":{\"start_ms\":240,\"end_ms\":1800,\"text\":\"你好，欢迎收听。\",\"speaker\":\"Speaker 1\"}}\n\n",
            "data: {\"type\":\"segment\",\"index\":1,\"total\":2,\"segment\":{\"start_ms\":1900,\"end_ms\":3500,\"text\":\"Thanks for joining!\",\"speaker\":\"Speaker 2\"}}\n\n",
            "data: {\"type\":\"done\",\"provider\":\"vercel_ai_gateway\",\"model\":\"fish-audio/transcribe-2-pro\",\"language\":\"zh\",\"duration_seconds\":3.5,\"text\":\"你好，欢迎收听。 Thanks for joining!\",\"segments\":[{\"start_ms\":240,\"end_ms\":1800,\"text\":\"你好，欢迎收听。\",\"speaker\":\"Speaker 1\"},{\"start_ms\":1900,\"end_ms\":3500,\"text\":\"Thanks for joining!\",\"speaker\":\"Speaker 2\"}]}\n\n",
        ]

        CloudSTTStubURLProtocol.register(host: host) { request in
            capturedAccept.withLock { $0 = request.value(forHTTPHeaderField: "Accept") }
            capturedAuth.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
            let resp = makeSTTHTTPResponse(url: endpoint, statusCode: 200, contentType: "text/event-stream; charset=utf-8")
            return (resp, sseFrames.map { Data($0.utf8) })
        }
        defer { CloudSTTStubURLProtocol.unregister(host: host) }

        let receivedStatuses = OSAllocatedUnfairLock<[CloudSTTStatusUpdate]>(initialState: [])
        let receivedSegments = OSAllocatedUnfairLock<[CloudSTTSegment]>(initialState: [])

        let result = await CloudSTTClient.transcribeStream(
            endpointURL: endpoint,
            audioURL: audioURL, subject: scopedSTTSubject,
            language: "zh-Hans",
            verbatim: false,
            bearerToken: "tok_test_123",
            httpClient: makeCloudSTTStubClient(),
            onStatus: { update in
                receivedStatuses.withLock { $0.append(update) }
            },
            onSegment: { seg in
                receivedSegments.withLock { $0.append(seg) }
            }
        )

        #expect(capturedAccept.withLock { $0 } == "text/event-stream")
        #expect(capturedAuth.withLock { $0 } == "Bearer tok_test_123")

        let statuses = receivedStatuses.withLock { $0 }
        #expect(statuses.count == 3)
        #expect(statuses[0] == CloudSTTStatusUpdate(stage: "downloading", message: "Fetching episode audio…"))
        #expect(statuses[1] == CloudSTTStatusUpdate(stage: "transcribing", message: "Transcribing with Fish Audio…"))
        #expect(statuses[2] == CloudSTTStatusUpdate(stage: "transcribing", message: "Transcribing with Fish Audio…", elapsedSeconds: 5.0))

        let segments = receivedSegments.withLock { $0 }
        #expect(segments == [
            CloudSTTSegment(startMS: 240, endMS: 1800, text: "你好，欢迎收听。", speaker: "Speaker 1"),
            CloudSTTSegment(startMS: 1900, endMS: 3500, text: "Thanks for joining!", speaker: "Speaker 2"),
        ])

        switch result {
        case .success(let sttResult):
            #expect(sttResult.language == "zh")
            #expect(sttResult.durationSeconds == 3.5)
            #expect(sttResult.provider == "vercel_ai_gateway")
            #expect(sttResult.model == "fish-audio/transcribe-2-pro")
            #expect(sttResult.segments == segments)
        case .failure(let err):
            Issue.record("Expected success, got error: \(err)")
        }
    }

    @Test("Seamlessly handles fallback application/json responses")
    func handlesJSONFallbackResponse() async {
        let host = "stt-json.readerpod.test"
        let endpoint = URL(string: "https://\(host)/v1/reader-audio/audio/transcribe")!
        let audioURL = URL(string: "https://cdn.example.com/cached.mp3")!

        let jsonPayload = """
        {
          "provider": "fish_audio",
          "model": "transcribe-2-pro",
          "text": "Cached podcast transcript.",
          "language": "en",
          "duration_seconds": 12.5,
          "segments": [
            {"start_ms": 0, "end_ms": 6200, "text": "Cached podcast transcript.", "speaker": "Speaker 1"}
          ]
        }
        """

        CloudSTTStubURLProtocol.register(host: host) { _ in
            let resp = makeSTTHTTPResponse(url: endpoint, statusCode: 200, contentType: "application/json")
            return (resp, [Data(jsonPayload.utf8)])
        }
        defer { CloudSTTStubURLProtocol.unregister(host: host) }

        let receivedSegments = OSAllocatedUnfairLock<[CloudSTTSegment]>(initialState: [])

        let result = await CloudSTTClient.transcribeStream(
            endpointURL: endpoint,
            audioURL: audioURL, subject: scopedSTTSubject, bearerToken: "synthetic",
            httpClient: makeCloudSTTStubClient(),
            onSegment: { seg in
                receivedSegments.withLock { $0.append(seg) }
            }
        )

        #expect(receivedSegments.withLock { $0 }.count == 1)
        switch result {
        case .success(let sttResult):
            #expect(sttResult.text == "Cached podcast transcript.")
            #expect(sttResult.language == "en")
            #expect(sttResult.provider == "fish_audio")
            #expect(sttResult.segments == [
                CloudSTTSegment(startMS: 0, endMS: 6200, text: "Cached podcast transcript.", speaker: "Speaker 1")
            ])
        case .failure(let err):
            Issue.record("Expected success, got error: \(err)")
        }
    }

    @Test("Maps structured audio_too_long SSE error and HTTP 413 request_too_large")
    func mapsStructuredAudioTooLongAndRequestTooLarge() async {
        let host = "stt-err.readerpod.test"
        let endpoint = URL(string: "https://\(host)/v1/reader-audio/audio/transcribe")!
        let audioURL = URL(string: "https://cdn.example.com/long.mp3")!

        // 1. SSE error frame with audio_too_long
        CloudSTTStubURLProtocol.register(host: host) { _ in
            let resp = makeSTTHTTPResponse(url: endpoint, statusCode: 200, contentType: "text/event-stream")
            let body = "data: {\"type\":\"status\",\"stage\":\"downloading\",\"message\":\"Fetching…\"}\n\n"
                + "data: {\"type\":\"error\",\"code\":\"audio_too_long\",\"message\":\"Exceeds 60 minutes\"}\n\n"
            return (resp, [Data(body.utf8)])
        }

        let sseErr = await CloudSTTClient.transcribeStream(
            endpointURL: endpoint,
            audioURL: audioURL, subject: scopedSTTSubject, bearerToken: "synthetic",
            httpClient: makeCloudSTTStubClient()
        )
        #expect(sseErr == .failure(.audioTooLong))

        // 2. HTTP 413 request_too_large
        CloudSTTStubURLProtocol.register(host: host) { _ in
            let resp = makeSTTHTTPResponse(url: endpoint, statusCode: 413, contentType: "application/json")
            return (resp, [Data(#"{"code":"request_too_large","message":"Too large"}"#.utf8)])
        }
        defer { CloudSTTStubURLProtocol.unregister(host: host) }

        let largeErr = await CloudSTTClient.transcribeStream(
            endpointURL: endpoint,
            audioURL: audioURL, subject: scopedSTTSubject, bearerToken: "synthetic",
            httpClient: makeCloudSTTStubClient()
        )
        #expect(largeErr == .failure(.requestTooLarge))
    }

    @Test("Maps HTTP 401 unauthorized to authRequired")
    func maps401ToAuthRequired() async {
        let host = "stt-auth.readerpod.test"
        let endpoint = URL(string: "https://\(host)/v1/reader-audio/audio/transcribe")!
        let audioURL = URL(string: "https://cdn.example.com/private.mp3")!

        CloudSTTStubURLProtocol.register(host: host) { _ in
            let resp = makeSTTHTTPResponse(url: endpoint, statusCode: 401, contentType: "application/json")
            return (resp, [Data(#"{"code":"UNAUTHORIZED","message":"Missing bearer token"}"#.utf8)])
        }
        defer { CloudSTTStubURLProtocol.unregister(host: host) }

        let result = await CloudSTTClient.transcribeStream(
            endpointURL: endpoint,
            audioURL: audioURL, subject: scopedSTTSubject, bearerToken: "synthetic",
            httpClient: makeCloudSTTStubClient()
        )
        #expect(result == .failure(.authRequired))
    }

    @Test("A stale subject never starts a second job, and the body names its exact edition")
    func verifiesEpisodeAndCoalescedJobs() async throws {
        let host = "stt-conflict.readerpod.test"
        let endpoint = try #require(URL(string: "https://\(host)/v1/reader-audio/audio/transcribe"))
        let audio = try #require(URL(string: "https://readerpod.invalid/episode.mp3"))
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        defer { CloudSTTStubURLProtocol.unregister(host: host) }
        for code in ["transcript_changed", "transcript_exists", "transcript_processing", "transcript_unverified"] {
            CloudSTTStubURLProtocol.register(host: host) { request in
                attempts.withLock { $0 += 1 }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic")
                var body = request.httpBody ?? Data()
                if body.isEmpty, let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var bytes = [UInt8](repeating: 0, count: 1024)
                    let count = stream.read(&bytes, maxLength: 1024)
                    if count > 0 { body = Data(bytes.prefix(count)) }
                }
                let parsed = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(parsed["library_item_id"] as? String == scopedSTTSubject.itemID.uuidString.lowercased())
                #expect(parsed["article_id"] as? String == scopedSTTSubject.articleID.uuidString.lowercased())
                #expect(parsed["content_version"] as? Int == 7)
                #expect(parsed["audio_url"] as? String == audio.absoluteString)
                let resp = makeSTTHTTPResponse(url: endpoint, statusCode: 409, contentType: "application/json")
                return (resp, [try JSONSerialization.data(withJSONObject: ["code": code])])
            }
            let result = await CloudSTTClient.transcribeStream(
                endpointURL: endpoint, audioURL: audio, subject: scopedSTTSubject,
                bearerToken: "synthetic", httpClient: makeCloudSTTStubClient()
            )
            #expect(result == .failure(code == "transcript_changed" ? .refreshInventory : .refreshTranscript))
        }
        for (subject, token) in [(scopedSTTSubject, " "),
                                  (.init(itemID: UUID(), articleID: UUID(), version: 0), "synthetic")] {
            let result = await CloudSTTClient.transcribeStream(
                endpointURL: endpoint, audioURL: audio, subject: subject,
                bearerToken: token, httpClient: makeCloudSTTStubClient()
            )
            #expect(result == .failure(.authRequired))
        }
        #expect(attempts.withLock { $0 } == 4)
    }
}

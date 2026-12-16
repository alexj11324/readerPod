import Foundation
import os
import Testing
@testable import ReaderPodCore

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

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
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
}

private func makeHTTPResponse(
    url: URL,
    statusCode: Int,
    headers: [String: String] = [:]
) -> HTTPURLResponse {
    var allHeaders = ["Content-Type": "application/json"]
    for (key, value) in headers {
        allHeaders[key] = value
    }
    return HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: allHeaders
    )!
}

@Suite("ResilientHTTPClient Chaos & Retry Tests")
struct ResilientHTTPClientTests {
    private actor InteractiveTransport: HTTPTransport {
        let code: Int
        private(set) var attempts = 0

        init(_ code: Int) { self.code = code }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            attempts += 1
            guard code != 0 else { throw URLError(.timedOut) }
            return (Data(), makeHTTPResponse(url: request.url!, statusCode: code))
        }
    }

    @Test("Only anonymous read requests can outlive their caller through implicit backoff")
    func noImplicitScopedOrMutationReplay() async throws {
        let url = try #require(URL(string: "https://example.invalid/contents"))
        for (method, field, safe) in [
            ("GET", "", true), ("HEAD", "", true), ("GET", "Authorization", false),
            ("GET", "Cookie", false), ("GET", "X-ReaderPod-Discover-Viewport", false),
            ("GET", "Idempotency-Key", false), ("GET", "X-API-Key", false),
            ("POST", "", false), ("PUT", "", false), ("PATCH", "", false), ("DELETE", "", false)
        ] {
            var request = URLRequest(url: url)
            request.httpMethod = method
            if !field.isEmpty { request.setValue("synthetic", forHTTPHeaderField: field) }
            for code in [429, 503, 0] {
                let transport = InteractiveTransport(code)
                let client = ResilientHTTPClient(transport: transport, sleeper: { _ in })
                do {
                    let (_, response) = try await client.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == code)
                } catch let error as URLError {
                    #expect(code == 0 && error.code == .timedOut)
                }
                let attempts = await transport.attempts
                #expect(attempts == (safe ? 3 : 1))
            }
        }
    }

    @Test("Explicit interactive attempts stop after one; default policy is unchanged")
    func interactiveAttemptsAndSharedDefaults() async throws {
        let request = URLRequest(url: URL(string: "https://example.invalid/discover/feed")!)
        for code in [429, 502, 503, 504, 0] {
            let transport = InteractiveTransport(code)
            let client = ResilientHTTPClient(transport: transport, sleeper: { _ in })
            do {
                let (_, response) = try await client.dataOnce(for: request)
                #expect((response as? HTTPURLResponse)?.statusCode == code)
            } catch let error as URLError {
                #expect(code == 0 && error.code == .timedOut)
            }
            let first = await transport.attempts
            #expect(first == 1)
            do {
                _ = try await client.data(for: request)
            } catch let error as URLError {
                #expect(code == 0 && error.code == .timedOut)
            }
            let total = await transport.attempts
            #expect(total == 4)
        }
    }

    @Test("Cancellation before an interactive call performs no network work")
    func cancelledInteractiveAttempt() async {
        let transport = InteractiveTransport(503)
        let client = ResilientHTTPClient(transport: transport)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await client.dataOnce(for: URLRequest(url: URL(string: "https://example.invalid/feed")!))
        }
        do {
            try await task.value
            Issue.record("Cancelled attempt unexpectedly succeeded")
        } catch {
            #expect(error is CancellationError)
        }
        let attempts = await transport.attempts
        #expect(attempts == 0)
    }

    private struct SimplePayload: Decodable, Equatable, Sendable {
        let ok: Bool
        let message: String
    }

    @Test("Respects HTTP 429 Retry-After header and succeeds on retry")
    func respects429RetryAfterAndRecovers() async throws {
        let host = "retry429.readerpod.test"
        let url = URL(string: "https://\(host)/v1/translations/blocks")!
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let recordedDelays = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])

        StubURLProtocol.register(host: host) { request in
            let current = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                return (
                    makeHTTPResponse(url: request.url ?? url, statusCode: 429, headers: ["Retry-After": "1.5"]),
                    Data(#"{"code":"RATE_LIMITED"}"#.utf8)
                )
            }
            return (
                makeHTTPResponse(url: request.url ?? url, statusCode: 200),
                Data(#"{"ok":true,"message":"recovered"}"#.utf8)
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                maxRetries: 2,
                baseBackoffSeconds: 0.25,
                maxBackoffSeconds: 5.0,
                jitterFactor: 0
            ),
            transport: makeStubSession(),
            sleeper: { delay in
                recordedDelays.withLock { $0.append(delay) }
            }
        )

        let payload: SimplePayload = try await client.decodeJSON(SimplePayload.self, for: URLRequest(url: url))
        #expect(payload == SimplePayload(ok: true, message: "recovered"))
        #expect(attempts.withLock { $0 } == 2)
        #expect(recordedDelays.withLock { $0 } == [1.5])
    }

    @Test("Retries HTTP 502 with exponential backoff and succeeds on third attempt")
    func retries502AndRecovers() async throws {
        let host = "retry502.readerpod.test"
        let url = URL(string: "https://\(host)/v1/authors/resolve?domain=paulgraham.com")!
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let recordedDelays = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])

        StubURLProtocol.register(host: host) { request in
            let current = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if current < 3 {
                return (
                    makeHTTPResponse(url: request.url ?? url, statusCode: 502),
                    Data(#"{"code":"BAD_GATEWAY"}"#.utf8)
                )
            }
            return (
                makeHTTPResponse(url: request.url ?? url, statusCode: 200),
                Data(#"{"ok":true,"message":"third-time-lucky"}"#.utf8)
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                maxRetries: 2,
                baseBackoffSeconds: 0.5,
                maxBackoffSeconds: 8.0,
                jitterFactor: 0
            ),
            transport: makeStubSession(),
            sleeper: { delay in
                recordedDelays.withLock { $0.append(delay) }
            },
            randomUnit: { 0.5 }
        )

        let payload: SimplePayload = try await client.decodeJSON(SimplePayload.self, for: URLRequest(url: url))
        #expect(payload == SimplePayload(ok: true, message: "third-time-lucky"))
        #expect(attempts.withLock { $0 } == 3)
        #expect(recordedDelays.withLock { $0 } == [0.5, 1.0])
    }

    @Test("Retries URLError.timedOut up to maxRetries and surfaces timeout when exhausted")
    func retriesTimeoutAndSurfacesError() async {
        let host = "timeout.readerpod.test"
        let url = URL(string: "https://\(host)/v1/extract")!
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let recordedDelays = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])

        StubURLProtocol.register(host: host) { _ in
            attempts.withLock { $0 += 1 }
            throw URLError(.timedOut)
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 5,
                maxRetries: 2,
                baseBackoffSeconds: 0.2,
                maxBackoffSeconds: 4.0,
                jitterFactor: 0
            ),
            transport: makeStubSession(),
            sleeper: { delay in
                recordedDelays.withLock { $0.append(delay) }
            }
        )

        do {
            let _: (Data, URLResponse) = try await client.data(for: URLRequest(url: url))
            Issue.record("Expected URLError(.timedOut) to be thrown")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(attempts.withLock { $0 } == 3)
        #expect(recordedDelays.withLock { $0 } == [0.2, 0.4])
    }

    @Test("Surfaces decodingFailed cleanly on truncated JSON without retrying 200 OK")
    func handlesTruncatedJSONCleanly() async {
        let host = "truncated.readerpod.test"
        let url = URL(string: "https://\(host)/v1/co-reader/co-reader/ask")!
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(host: host) { request in
            attempts.withLock { $0 += 1 }
            let truncated = Data(#"{"ok":true,"message":"incompl"#.utf8)
            return (makeHTTPResponse(url: request.url ?? url, statusCode: 200), truncated)
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(maxRetries: 2, jitterFactor: 0),
            transport: makeStubSession(),
            sleeper: { _ in }
        )

        do {
            let _: SimplePayload = try await client.decodeJSON(SimplePayload.self, for: URLRequest(url: url))
            Issue.record("Expected ResilientHTTPClientError.decodingFailed")
        } catch let error as ResilientHTTPClientError {
            if case .decodingFailed(let detail) = error {
                #expect(!detail.isEmpty)
            } else {
                Issue.record("Expected decodingFailed, got \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(attempts.withLock { $0 } == 1)
    }

    @Test("Opens per-host circuit breaker after threshold failures and recovers after cooldown")
    func circuitBreakerOpensAndRecovers() async throws {
        let host = "breaker.readerpod.test"
        let url = URL(string: "https://\(host)/v1/extract")!
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let clock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_765_000_000))
        let shouldFail = OSAllocatedUnfairLock<Bool>(initialState: true)

        StubURLProtocol.register(host: host) { request in
            attempts.withLock { $0 += 1 }
            if shouldFail.withLock({ $0 }) {
                return (makeHTTPResponse(url: request.url ?? url, statusCode: 503), Data())
            }
            return (
                makeHTTPResponse(url: request.url ?? url, statusCode: 200),
                Data(#"{"ok":true,"message":"healthy"}"#.utf8)
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                maxRetries: 1,
                baseBackoffSeconds: 0.1,
                maxBackoffSeconds: 1.0,
                jitterFactor: 0,
                circuitBreakerFailureThreshold: 2,
                circuitBreakerCooldownSeconds: 30
            ),
            transport: makeStubSession(),
            sleeper: { _ in },
            nowProvider: { clock.withLock { $0 } }
        )

        // First call fails twice (attempt 1 + 1 retry) -> trips breaker (threshold = 2)
        let (_, response) = try await client.data(for: URLRequest(url: url))
        #expect((response as? HTTPURLResponse)?.statusCode == 503)
        #expect(attempts.withLock { $0 } == 2)

        // Immediate next call fails fast without hitting transport
        do {
            _ = try await client.data(for: URLRequest(url: url))
            Issue.record("Expected circuitBreakerOpen")
        } catch let error as ResilientHTTPClientError {
            if case .circuitBreakerOpen(let failedHost, let retryAfter) = error {
                #expect(failedHost == host)
                #expect(retryAfter == 30)
            } else {
                Issue.record("Expected circuitBreakerOpen, got \(error)")
            }
        }
        #expect(attempts.withLock { $0 } == 2)

        // Advance clock past cooldown and restore backend health
        clock.withLock { $0 = $0.addingTimeInterval(31) }
        shouldFail.withLock { $0 = false }

        let payload: SimplePayload = try await client.decodeJSON(SimplePayload.self, for: URLRequest(url: url))
        #expect(payload == SimplePayload(ok: true, message: "healthy"))
        #expect(attempts.withLock { $0 } == 3)
    }

    @Test("Failures on /v1/extract never trip circuit breaker for /v1/reader-audio or /v1/translations on same gateway host")
    func extractFailuresDoNotBlockAudioOrTranslationOnSameHost() async throws {
        let host = "shared-gateway.readerpod.test"
        let extractURL = URL(string: "https://\(host)/v1/extract")!
        let ttsURL = URL(string: "https://\(host)/v1/reader-audio/audio/synthesize")!
        let voicesURL = URL(string: "https://\(host)/v1/reader-audio/audio/voices?lang=zh-Hans")!
        let transcribeURL = URL(string: "https://\(host)/v1/reader-audio/audio/transcribe")!
        let translateURL = URL(string: "https://\(host)/v1/translations/blocks")!
        let clock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_765_000_000))
        let extractAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let ttsAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path == "/v1/extract" {
                extractAttempts.withLock { $0 += 1 }
                return (
                    makeHTTPResponse(url: request.url ?? extractURL, statusCode: 502),
                    Data(#"{"code":"UPSTREAM_HTTP_ERROR","status":403}"#.utf8)
                )
            }
            if path == "/v1/reader-audio/audio/transcribe" {
                return (makeHTTPResponse(url: request.url ?? transcribeURL, statusCode: 503), Data())
            }
            if path == "/v1/reader-audio/audio/synthesize" {
                ttsAttempts.withLock { $0 += 1 }
                return (
                    makeHTTPResponse(url: request.url ?? ttsURL, statusCode: 200, headers: ["Content-Type": "audio/mpeg"]),
                    Data(repeating: 0xAA, count: 512)
                )
            }
            return (
                makeHTTPResponse(url: request.url ?? translateURL, statusCode: 200),
                Data(#"{"ok":true,"message":"isolated"}"#.utf8)
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                maxRetries: 1,
                baseBackoffSeconds: 0.05,
                maxBackoffSeconds: 0.5,
                jitterFactor: 0,
                circuitBreakerFailureThreshold: 2,
                circuitBreakerCooldownSeconds: 30
            ),
            transport: makeStubSession(),
            sleeper: { _ in },
            nowProvider: { clock.withLock { $0 } }
        )

        // 1. Trip /v1/extract breaker via upstream 502s (e.g., publisher 403 during background healing).
        let (_, extractResp) = try await client.data(for: URLRequest(url: extractURL))
        #expect((extractResp as? HTTPURLResponse)?.statusCode == 502)
        #expect(extractAttempts.withLock { $0 } == 2)

        // Confirm /v1/extract itself is now circuit-broken.
        do {
            _ = try await client.data(for: URLRequest(url: extractURL))
            Issue.record("Expected /v1/extract circuit breaker to be open")
        } catch let error as ResilientHTTPClientError {
            if case .circuitBreakerOpen(let failedHost, _) = error {
                #expect(failedHost == host)
            } else {
                Issue.record("Expected circuitBreakerOpen, got \(error)")
            }
        }

        // 2. Also trip /v1/reader-audio/audio/transcribe (heavy STT) to ensure it does not block interactive TTS.
        let (_, sttResp) = try await client.data(for: URLRequest(url: transcribeURL))
        #expect((sttResp as? HTTPURLResponse)?.statusCode == 503)

        // 3. Voice preview / TTS synthesis on the exact same gateway host MUST remain healthy.
        let (audioData, ttsResp) = try await client.data(for: URLRequest(url: ttsURL))
        #expect((ttsResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(audioData.count == 512)
        #expect(ttsAttempts.withLock { $0 } == 1)

        // 4. Voices catalog and translation routes on the same gateway host MUST also remain healthy.
        let voicesPayload: SimplePayload = try await client.decodeJSON(SimplePayload.self, for: URLRequest(url: voicesURL))
        #expect(voicesPayload == SimplePayload(ok: true, message: "isolated"))

        let translatePayload: SimplePayload = try await client.decodeJSON(SimplePayload.self, for: URLRequest(url: translateURL))
        #expect(translatePayload == SimplePayload(ok: true, message: "isolated"))

        // 5. resetCircuitBreaker(forHost:) clears all service-scoped breakers for that host.
        client.resetCircuitBreaker(forHost: host)
        let (_, retriedExtractResp) = try await client.data(for: URLRequest(url: extractURL))
        #expect((retriedExtractResp as? HTTPURLResponse)?.statusCode == 502)
        #expect(extractAttempts.withLock { $0 } == 4)
    }
}

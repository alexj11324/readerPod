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
    private struct SimplePayload: Decodable, Equatable, Sendable {
        let ok: Bool
        let message: String
    }

    @Test("Audio stream 401, opaque 402 and 403 preserve distinct actionable refusals",
          .timeLimit(.minutes(1)), arguments: ["401", "402-opaque", "402-unknown", "402-conflict", "403"])
    @MainActor
    func audioStreamAuthRefusal(_ fixture: String) async throws {
        let statusCode = fixture.hasPrefix("402") ? 402 : (fixture == "401" ? 401 : 403)
        let host = "audio-refusal-\(UUID().uuidString.lowercased()).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/v1/reader-audio/audio/synthesize"))
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        StubURLProtocol.register(host: host) { _ in
            attempts.withLock { $0 += 1 }
            let body: String = switch fixture {
            case "401": #"{"code":"TOKEN_EXPIRED"}"#
            case "402-opaque": #"{"code":"TIER_REQUIRED","current_tier":"free"}"#
            case "402-unknown": #"{"code":"QUOTA_EXCEEDED","reason":"UNKNOWN_ALLOWANCE","current_tier":"free","required_tier":"plus"}"#
            case "402-conflict": #"{"code":"MONTHLY_QUOTA_EXCEEDED","reason":"FRONTIER_TTS_DURATION_EXCEEDED","current_tier":"trial","required_tier":"pro"}"#
            default: #"{"code":"UNKNOWN_SKU","reason":"UNKNOWN_SKU","current_tier":"plus"}"#
            }
            return (makeHTTPResponse(url: url, statusCode: statusCode), Data(body.utf8))
        }
        defer { StubURLProtocol.unregister(host: host) }
        let client = ResilientHTTPClient(streamingSession: makeStubSession())
        let player = StreamingMP3AudioPlayer()
        defer { player.stop() }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let failure: AudioPlaybackFailure? = await withCheckedContinuation { end in
            player.playStream(request: request, rate: 1, httpClient: client,
                onComplete: { _, _ in end.resume(returning: nil) },
                onError: { end.resume(returning: $0 as? AudioPlaybackFailure) })
        }
        #expect(failure == (statusCode == 401 ? .signInRequired(reauthenticate: true) : .voiceRequestDeclined))
        #expect(failure?.canRetry == false)
        #expect(failure?.preferredUpgradeTier == nil)
        #expect(attempts.withLock { $0 } == 1)
        #expect(!player.isPlaying)
    }

    @Test("Recognized Frontier quota from the actual byte stream remains typed", .timeLimit(.minutes(1)))
    @MainActor
    func streamRetainsExplicitFrontierTrialQuota() async throws {
        let host = "audio-frontier-\(UUID().uuidString.lowercased()).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/v1/reader-audio/audio/synthesize"))
        StubURLProtocol.register(host: host) { _ in
            let body = #"{"code":"QUOTA_EXCEEDED","reason":"FRONTIER_TTS_DURATION_EXCEEDED","current_tier":"trial","required_tier":"pro"}"#
            return (makeHTTPResponse(url: url, statusCode: 402), Data(body.utf8))
        }
        defer { StubURLProtocol.unregister(host: host) }
        let player = StreamingMP3AudioPlayer()
        defer { player.stop() }
        let client = ResilientHTTPClient(streamingSession: makeStubSession())
        let error: EdgeQuotaError? = await withCheckedContinuation { end in
            player.playStream(request: URLRequest(url: url), rate: 1, httpClient: client,
                onComplete: { _, _ in end.resume(returning: nil) },
                onError: { end.resume(returning: $0 as? EdgeQuotaError) })
        }
        let quota = try #require(error)
        #expect(quota.errorCode == "FRONTIER_TTS_DURATION_EXCEEDED")
        #expect(AudioPlaybackFailure.admission(quota).preferredUpgradeTier == .pro)
        #expect(AudioPlaybackFailure.admission(quota).isFrontierAllowanceExhausted)
        #expect(!player.isPlaying)
    }

    @Test("A byte stream flushes its last fragment and cannot turn an incomplete MP3 into playback",
          arguments: [1, 1023, 1024, 1025, 4097, 5121])
    @MainActor
    func audioByteStreamFlushesItsLastFragment(byteCount: Int) async throws {
        let host = "tail-\(byteCount).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/audio"))
        // An unfinished 16 KiB ID3 tag gives AsyncBytes a real MP3 header without starting the audio device.
        let header = Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 1, 0, 0])
        let bytes = (header + Data(repeating: 0, count: byteCount)).prefix(byteCount)
        StubURLProtocol.register(host: host) { _ in
            (makeHTTPResponse(url: url, statusCode: 200, headers: ["Content-Type": "audio/mpeg"]), bytes)
        }
        defer { StubURLProtocol.unregister(host: host) }
        let player = StreamingMP3AudioPlayer()
        defer { player.stop() }
        let client = ResilientHTTPClient(streamingSession: makeStubSession())
        let error: StreamingMP3Error? = await withCheckedContinuation { end in
            player.playStream(
                request: URLRequest(url: url), rate: 1, httpClient: client,
                onComplete: { _, _ in end.resume(returning: nil) },
                onError: { end.resume(returning: $0 as? StreamingMP3Error) }
            )
        }
        guard case .emptyAudioStream = error else {
            Issue.record("An incomplete stream should fail as empty audio, got \(String(describing: error))")
            return
        }
        #expect(player.accumulatedData == bytes)
        #expect(player.isStreaming == false)
        #expect(player.isPlaying == false)
    }

    @Test("Only the active narration can end buffering or report a voice rejection",
          .timeLimit(.minutes(1)), arguments: [0, 1, 3, 8])
    @MainActor
    func switchedNarrationDropsStaleFailures(switches: Int) async throws {
        let host = "switch-\(switches).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/audio"))
        StubURLProtocol.register(host: host) { _ in
            (makeHTTPResponse(url: url, statusCode: 200, headers: ["Content-Type": "audio/mpeg"]), Data())
        }
        defer { StubURLProtocol.unregister(host: host) }
        let player = StreamingMP3AudioPlayer()
        defer { player.stop() }
        let client = ResilientHTTPClient(streamingSession: makeStubSession())
        let (errors, sender) = AsyncStream<String>.makeStream()

        func play(_ index: Int) {
            player.playStream(
                request: URLRequest(url: url), rate: 1, httpClient: client,
                onHeaderValidation: { _ in
                    #expect(player.isStreaming, "A previous response stopped request \(index)")
                    // Switch before the old rejection is delivered, without racing a wall clock.
                    if index < switches { play(index + 1) }
                    return "rejected-\(index)"
                },
                onError: { error in
                    guard case StreamingMP3Error.rejectedResponseHeader(let reason) = error else {
                        Issue.record("Unexpected playback error: \(error)")
                        return sender.finish()
                    }
                    sender.yield(reason)
                    if index == switches { sender.finish() }
                }
            )
        }
        play(0)
        var reported: [String] = []
        for await reason in errors { reported.append(reason) }
        #expect(reported == ["rejected-\(switches)"])
        #expect(player.isStreaming == false)
        #expect(player.isPlaying == false)
    }

    @Test("Article audio stream preserves the Edge's Nova admission reason",
          arguments: ["TIER_REQUIRED", "QUOTA_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED", "DAILY_QUOTA_EXCEEDED", "FRONTIER_TTS_DURATION_EXCEEDED"])
    @MainActor
    func articleAudioKeepsQuotaError(_ code: String) async throws {
        let host = "nova-\(UUID().uuidString.lowercased()).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/v1/reader-audio/audio/synthesize"))
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        StubURLProtocol.register(host: host) { request in
            attempts.withLock { $0 += 1 }
            let status: Int
            let body: String
            switch code {
            case "TIER_REQUIRED":
                status = 402
                body = #"{"code":"TIER_REQUIRED","reason":"FRONTIER_TTS_REQUIRES_PRO","required_tier":"pro","current_tier":"plus"}"#
            case "DAILY_QUOTA_EXCEEDED":
                status = 429
                body = #"{"code":"RATE_LIMITED","reason":"DAILY_QUOTA_EXCEEDED","required_tier":"pro","current_tier":"trial","reset_at":"2027-01-01T00:00:00.000Z","retry_after_seconds":120}"#
            case "QUOTA_EXCEEDED":
                // Legacy generic quota has no authoritative reason to promote.
                status = 402
                body = #"{"code":"QUOTA_EXCEEDED","required_tier":null,"current_tier":"pro","reset_at":"2027-01-01T00:00:00.000Z"}"#
            case "MONTHLY_QUOTA_EXCEEDED":
                // The deployed ledger sends a generic outer code AND a typed
                // reason. Retain the latter without guessing a new plan.
                status = 402
                body = #"{"code":"QUOTA_EXCEEDED","reason":"MONTHLY_QUOTA_EXCEEDED","required_tier":null,"current_tier":"pro","reset_at":"2027-01-01T00:00:00.000Z"}"#
            case "FRONTIER_TTS_DURATION_EXCEEDED":
                status = 402
                body = #"{"code":"QUOTA_EXCEEDED","reason":"FRONTIER_TTS_DURATION_EXCEEDED","required_tier":"pro","current_tier":"trial","reset_at":"2027-01-01T00:00:00.000Z"}"#
            default:
                return (makeHTTPResponse(url: request.url ?? url, statusCode: 500), Data())
            }
            return (makeHTTPResponse(url: request.url ?? url, statusCode: status), Data(body.utf8))
        }
        defer { StubURLProtocol.unregister(host: host) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let client = ResilientHTTPClient(streamingSession: makeStubSession())
        let player = StreamingMP3AudioPlayer()
        defer { player.stop() }
        let error: EdgeQuotaError? = await withCheckedContinuation { continuation in
            player.playStream(request: request, rate: 1, httpClient: client,
                              onComplete: { _, _ in continuation.resume(returning: nil) },
                              onError: { continuation.resume(returning: $0 as? EdgeQuotaError) })
        }
        let quotaError = try #require(error)
        #expect(quotaError.errorCode == code)
        #expect(attempts.withLock { $0 } == 1)
        let feedback = AudioPlaybackFailure.admission(quotaError)
        #expect(!feedback.canRetry)
        #expect(!feedback.compactMessage.contains("retry"))
        #expect(!player.isPlaying)
        #expect(!player.isStreaming)
        switch quotaError {
        case .tierRequired(let requiredTier, let currentTier, _, _):
            #expect(code == "TIER_REQUIRED")
            #expect(requiredTier == .pro)
            #expect(currentTier == .plus)
            #expect(feedback.compactMessage == "ReaderPod Pro required")
        case .quotaExceeded(let currentTier, let upgradeTier, let resetAt, let retryAfter, let typedCode, _):
            #expect(typedCode == code)
            if code == "DAILY_QUOTA_EXCEEDED" {
                #expect(currentTier == .trial)
                #expect(upgradeTier == .pro)
                #expect(retryAfter == 120)
                #expect(quotaError.userMessage.contains("daily allowance"))
                #expect(feedback.compactMessage == "Daily allowance reached")
            } else if code == "FRONTIER_TTS_DURATION_EXCEEDED" {
                #expect(currentTier == .trial)
                #expect(upgradeTier == .pro)
                #expect(retryAfter == nil)
                #expect(feedback.preferredUpgradeTier == .pro)
                #expect(feedback.compactMessage == "Trial Frontier allowance reached")
                #expect(feedback.isFrontierAllowanceExhausted)
            } else {
                #expect(code == "QUOTA_EXCEEDED" || code == "MONTHLY_QUOTA_EXCEEDED")
                #expect(currentTier == .pro)
                #expect(upgradeTier == nil)
                #expect(retryAfter == nil)
                #expect(feedback.preferredUpgradeTier == nil)
                #expect(feedback.compactMessage == "Usage limit reached")
                #expect(!feedback.isFrontierAllowanceExhausted)
            }
            #expect(resetAt == Date(timeIntervalSince1970: 1_798_761_600))
        case .rateLimited:
            Issue.record("An exhausted allowance must not be classified as burst pacing")
        case .membershipUnavailable:
            Issue.record("Expected tier/quota refusal, not membership unavailable")
        }
    }

    @Test("ReaderPodURLSessions.api uses explicit bounded 15s request and 30s resource timeouts")
    func apiSessionHasBoundedTimeouts() {
        let config = ReaderPodURLSessions.api.configuration
        #expect(config.timeoutIntervalForRequest == 15)
        #expect(config.timeoutIntervalForResource == 30)
        #expect(ResilientHTTPClient.interactive.configuration.defaultTimeout == 10)
        #expect(ResilientHTTPClient.interactive.configuration.maxRetries == 0)
    }

    @Test("Overrides Foundation's 60s default timeoutInterval with configuration.defaultTimeout while preserving explicit custom timeouts")
    func appliesDefaultTimeoutOverFoundationDefault() async throws {
        let host = "timeout-override-\(UUID().uuidString.lowercased()).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/v1/discover/feed"))
        let capturedTimeouts = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])

        StubURLProtocol.register(host: host) { request in
            capturedTimeouts.withLock { $0.append(request.timeoutInterval) }
            return (
                makeHTTPResponse(url: request.url ?? url, statusCode: 200),
                Data(#"{"ok":true,"message":"fast"}"#.utf8)
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(defaultTimeout: 10, maxRetries: 0),
            transport: makeStubSession(),
            sleeper: { _ in }
        )

        // Default Foundation URLRequest has timeoutInterval == 60.0 -> must become 10.0.
        let defaultReq = URLRequest(url: url)
        #expect(defaultReq.timeoutInterval == 60.0)
        _ = try await client.data(for: defaultReq)

        // Explicit custom timeout (e.g. 12s) must be preserved.
        var customReq = URLRequest(url: url)
        customReq.timeoutInterval = 12
        _ = try await client.data(for: customReq)

        #expect(capturedTimeouts.withLock { $0 } == [10.0, 12.0])
    }

    @Test("Never retries true offline errors and never poisons the circuit breaker on reconnect",
          arguments: [URLError.Code.notConnectedToInternet, URLError.Code.dataNotAllowed])
    func offlineErrorsNeverRetryOrPoisonCircuitBreaker(code: URLError.Code) async throws {
        let host = "offline-nopoison-\(UUID().uuidString.lowercased()).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/v1/library/items"))
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let isOffline = OSAllocatedUnfairLock<Bool>(initialState: true)

        StubURLProtocol.register(host: host) { request in
            attempts.withLock { $0 += 1 }
            if isOffline.withLock({ $0 }) {
                throw URLError(code)
            }
            return (
                makeHTTPResponse(url: request.url ?? url, statusCode: 200),
                Data(#"{"ok":true,"message":"reconnected"}"#.utf8)
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 10,
                maxRetries: 2,
                baseBackoffSeconds: 0.1,
                maxBackoffSeconds: 1.0,
                jitterFactor: 0,
                circuitBreakerFailureThreshold: 2,
                circuitBreakerCooldownSeconds: 30
            ),
            transport: makeStubSession(),
            sleeper: { _ in }
        )

        // 4 consecutive offline attempts must execute 1 attempt each (zero retries) and NEVER trip breaker.
        for expectedAttempts in 1...4 {
            do {
                _ = try await client.data(for: URLRequest(url: url))
                Issue.record("Expected offline URLError(\(code))")
            } catch let error as URLError {
                #expect(error.code == code)
            }
            #expect(attempts.withLock { $0 } == expectedAttempts)
        }

        // Immediate reconnect succeeds without 30s circuit breaker penalty!
        isOffline.withLock { $0 = false }
        let payload: SimplePayload = try await client.decodeJSON(SimplePayload.self, for: URLRequest(url: url))
        #expect(payload == SimplePayload(ok: true, message: "reconnected"))
        #expect(attempts.withLock { $0 } == 5)
    }

    @Test("HTTP 503 MEMBERSHIP_UNAVAILABLE parses cleanly in audio stream and never poisons TTS circuit breaker")
    @MainActor
    func membershipUnavailable503NeverPoisonsTTSCircuitBreaker() async throws {
        let host = "tts-membership-\(UUID().uuidString.lowercased()).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/v1/reader-audio/audio/synthesize"))
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let shouldReturnMembership503 = OSAllocatedUnfairLock<Bool>(initialState: true)

        StubURLProtocol.register(host: host) { request in
            attempts.withLock { $0 += 1 }
            if shouldReturnMembership503.withLock({ $0 }) {
                let body = #"{"code":"MEMBERSHIP_UNAVAILABLE","message":"Could not verify subscription tier right now."}"#
                return (makeHTTPResponse(url: request.url ?? url, statusCode: 503), Data(body.utf8))
            }
            return (
                makeHTTPResponse(url: request.url ?? url, statusCode: 200, headers: ["Content-Type": "audio/mpeg"]),
                Data(repeating: 0xAA, count: 512)
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 10,
                maxRetries: 2,
                circuitBreakerFailureThreshold: 2,
                circuitBreakerCooldownSeconds: 30
            ),
            transport: makeStubSession(),
            streamingSession: makeStubSession(),
            sleeper: { _ in }
        )

        // 1. Streaming path (bytes + StreamingMP3AudioPlayer): 3 consecutive 503 MEMBERSHIP_UNAVAILABLE
        // responses must parse as EdgeQuotaError.membershipUnavailable and NEVER open the TTS breaker.
        let player = StreamingMP3AudioPlayer()
        for _ in 1...3 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            let error: EdgeQuotaError? = await withCheckedContinuation { continuation in
                player.playStream(
                    request: request,
                    rate: 1,
                    httpClient: client,
                    onError: { continuation.resume(returning: $0 as? EdgeQuotaError) }
                )
            }
            let quotaError = try #require(error)
            #expect(quotaError.errorCode == "MEMBERSHIP_UNAVAILABLE")
            let feedback = AudioPlaybackFailure.admission(quotaError)
            #expect(feedback.canRetry)
            #expect(!feedback.message.lowercased().contains("offline"))
        }
        #expect(attempts.withLock { $0 } == 3)

        // 2. Data path: also must not retry or poison breaker on 503 MEMBERSHIP_UNAVAILABLE.
        var dataReq = URLRequest(url: url)
        dataReq.httpMethod = "POST"
        let (data503, resp503) = try await client.data(for: dataReq)
        #expect((resp503 as? HTTPURLResponse)?.statusCode == 503)
        #expect(EdgeQuotaError.parse(statusCode: 503, data: data503)?.errorCode == "MEMBERSHIP_UNAVAILABLE")
        #expect(attempts.withLock { $0 } == 4)

        // 3. Immediately after membership verification recovers, TTS succeeds with zero breaker cooldown.
        shouldReturnMembership503.withLock { $0 = false }
        let (audioData, okResp) = try await client.data(for: dataReq)
        #expect((okResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(audioData.count == 512)
        #expect(attempts.withLock { $0 } == 5)
    }

    @Test("An audio refusal from an invalidated account does not update playback")
    @MainActor
    func articleAudioRejectsStaleAccountFeedback() async throws {
        let host = "nova-lease-\(UUID().uuidString.lowercased()).readerpod.test"
        let url = try #require(URL(string: "https://\(host)/v1/reader-audio/audio/synthesize"))
        StubURLProtocol.register(host: host) { request in
            let body = #"{"code":"TIER_REQUIRED","required_tier":"pro","current_tier":"plus"}"#
            return (makeHTTPResponse(url: request.url ?? url, statusCode: 402), Data(body.utf8))
        }
        defer { StubURLProtocol.unregister(host: host) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let client = ResilientHTTPClient(streamingSession: makeStubSession())
        let player = StreamingMP3AudioPlayer()
        let deliveredOldError: Bool = await withCheckedContinuation { continuation in
            var leaseIsCurrent = true
            var completed = false
            func finish(delivered: Bool) {
                guard !completed else {
                    Issue.record("The invalidated response must not also deliver an error")
                    return
                }
                completed = true
                continuation.resume(returning: delivered)
            }
            player.playStream(request: request, rate: 1, httpClient: client, onHeaderValidation: { _ in
                // The account switches after headers, before the asynchronous body is consumed.
                leaseIsCurrent = false
                return nil
            }, canContinue: {
                if !leaseIsCurrent { finish(delivered: false) }
                return leaseIsCurrent
            }, onError: { _ in finish(delivered: true) })
        }
        #expect(!deliveredOldError)
        #expect(!player.isStreaming)
    }

    @Test("Narration progress advances through unspaced Chinese without splitting UTF-16 characters")
    func spokenProgressUsesStableNativeBoundaries() throws {
        let chinese = "这是一个没有空格的完整中文段落，听读高亮应该逐步向前。"
        let english = "A careful reader hears one passage and continues to the next."
        let withEmoji = "甲👩🏽‍💻乙，继续听下一句。"
        for text in [chinese, english, withEmoji] {
            let progress = SpokenTextProgress(text: text)
            let start = try #require(progress.range(elapsed: 0.1, duration: 12))
            let middle = try #require(progress.range(elapsed: 5, duration: 12))
            let end = try #require(progress.range(elapsed: 12, duration: 12))
            #expect(start.length < middle.length)
            #expect(middle.length < end.length)
            #expect(end.length == text.utf16.count)
            for range in [start, middle, end] {
                #expect(Range(range, in: text) != nil)
            }
            #expect(progress.range(elapsed: 0, duration: 12) == nil)
            #expect(progress.range(elapsed: 5, duration: 12) == middle)
        }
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

    @Test("Discover sub-routes have isolated circuit breakers so /v1/discover/signals 5xx cannot trip /v1/discover/feed")
    func discoverSubRoutesIsolateCircuitBreakers() async throws {
        let host = "discover-cb-test-\(UUID().uuidString.lowercased()).readerpod.invalid"
        let feedURL = try #require(URL(string: "https://\(host)/v1/discover/feed"))
        let signalsURL = try #require(URL(string: "https://\(host)/v1/discover/signals"))
        let relatedURL = try #require(URL(string: "https://\(host)/v1/discover/related"))
        let prefsURL = try #require(URL(string: "https://\(host)/v1/discover/preferences/reset"))

        #expect(ResilientHTTPClient.circuitBreakerScope(for: feedURL) == "\(host)/v1/discover/feed")
        #expect(ResilientHTTPClient.circuitBreakerScope(for: signalsURL) == "\(host)/v1/discover/signals")
        #expect(ResilientHTTPClient.circuitBreakerScope(for: relatedURL) == "\(host)/v1/discover/related")
        #expect(ResilientHTTPClient.circuitBreakerScope(for: prefsURL) == "\(host)/v1/discover/preferences")

        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            if url.path.contains("/discover/signals") {
                return (makeHTTPResponse(url: url, statusCode: 503), Data())
            }
            return (makeHTTPResponse(url: url, statusCode: 200), Data("{\"sections\":[]}".utf8))
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                maxRetries: 0,
                circuitBreakerFailureThreshold: 2,
                circuitBreakerCooldownSeconds: 30
            ),
            transport: makeStubSession(),
            sleeper: { _ in }
        )

        // Trip /v1/discover/signals breaker with consecutive 503s.
        _ = try await client.data(for: URLRequest(url: signalsURL))
        _ = try await client.data(for: URLRequest(url: signalsURL))

        do {
            _ = try await client.data(for: URLRequest(url: signalsURL))
            Issue.record("Expected /v1/discover/signals circuit breaker to be open")
        } catch let error as ResilientHTTPClientError {
            if case .circuitBreakerOpen = error {
                // Expected
            } else {
                Issue.record("Unexpected ResilientHTTPClientError: \(error)")
            }
        }

        // /v1/discover/feed, /related, and /preferences MUST remain unaffected and succeed.
        let (_, feedResp) = try await client.data(for: URLRequest(url: feedURL))
        let (_, relatedResp) = try await client.data(for: URLRequest(url: relatedURL))
        let (_, prefsResp) = try await client.data(for: URLRequest(url: prefsURL))
        #expect((feedResp as? HTTPURLResponse)?.statusCode == 200)
        #expect((relatedResp as? HTTPURLResponse)?.statusCode == 200)
        #expect((prefsResp as? HTTPURLResponse)?.statusCode == 200)
    }
}

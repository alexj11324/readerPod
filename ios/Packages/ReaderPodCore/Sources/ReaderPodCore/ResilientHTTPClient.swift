import Foundation
import os

public enum ResilientHTTPClientError: Error, Equatable, Sendable {
    case circuitBreakerOpen(host: String, retryAfter: TimeInterval)
    case invalidHTTPResponse
    case httpStatus(statusCode: Int, body: String)
    case decodingFailed(String)
}

public struct ResilientHTTPClientConfiguration: Equatable, Sendable {
    public let defaultTimeout: TimeInterval
    public let maxRetries: Int
    public let baseBackoffSeconds: TimeInterval
    public let maxBackoffSeconds: TimeInterval
    public let jitterFactor: Double
    public let retryableStatusCodes: Set<Int>
    public let circuitBreakerFailureThreshold: Int
    public let circuitBreakerCooldownSeconds: TimeInterval

    public init(
        defaultTimeout: TimeInterval = 25,
        maxRetries: Int = 2,
        baseBackoffSeconds: TimeInterval = 0.4,
        maxBackoffSeconds: TimeInterval = 8.0,
        jitterFactor: Double = 0.25,
        retryableStatusCodes: Set<Int> = [429, 502, 503, 504],
        circuitBreakerFailureThreshold: Int = 5,
        circuitBreakerCooldownSeconds: TimeInterval = 30.0
    ) {
        self.defaultTimeout = defaultTimeout
        self.maxRetries = max(0, maxRetries)
        self.baseBackoffSeconds = max(0, baseBackoffSeconds)
        self.maxBackoffSeconds = max(baseBackoffSeconds, maxBackoffSeconds)
        self.jitterFactor = min(max(jitterFactor, 0), 1)
        self.retryableStatusCodes = retryableStatusCodes
        self.circuitBreakerFailureThreshold = max(1, circuitBreakerFailureThreshold)
        self.circuitBreakerCooldownSeconds = max(0, circuitBreakerCooldownSeconds)
    }
}

/// Shared resilient HTTP transport with configurable timeouts, jittered exponential backoff retries
/// on transient status codes (`429`, `502`, `503`, `504`) and network errors, `Retry-After` support,
/// and a per-host circuit breaker.
public final class ResilientHTTPClient: HTTPTransport, Sendable {
    private struct HostCircuitState: Sendable {
        var consecutiveFailures: Int = 0
        var openUntil: Date?
    }

    public static let shared = ResilientHTTPClient()

    /// Interactive pull-to-refresh & user-initiated read client: fails fast (10s timeout, zero retries)
    /// so user gestures never hang behind multi-attempt exponential backoff.
    public static let interactive = ResilientHTTPClient(
        configuration: ResilientHTTPClientConfiguration(
            defaultTimeout: 10,
            maxRetries: 0,
            baseBackoffSeconds: 0.4,
            maxBackoffSeconds: 2.0,
            jitterFactor: 0.25,
            circuitBreakerFailureThreshold: 5,
            circuitBreakerCooldownSeconds: 30.0
        ),
        transport: ReaderPodURLSessions.api,
        streamingSession: ReaderPodURLSessions.api
    )

    /// Foundation's `URLRequest(url:)` assigns a default `timeoutInterval` of `60.0` seconds.
    private static let foundationDefaultTimeout: TimeInterval = 60.0

    public let configuration: ResilientHTTPClientConfiguration
    private let transport: any HTTPTransport
    private let streamingSession: URLSession
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let nowProvider: @Sendable () -> Date
    private let randomUnit: @Sendable () -> Double
    private let circuitState = OSAllocatedUnfairLock<[String: HostCircuitState]>(initialState: [:])

    public init(
        configuration: ResilientHTTPClientConfiguration = ResilientHTTPClientConfiguration(),
        transport: (any HTTPTransport)? = nil,
        streamingSession: URLSession? = nil,
        sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        randomUnit: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }
    ) {
        self.configuration = configuration
        if let injectedSession = streamingSession ?? (transport as? URLSession) {
            self.streamingSession = injectedSession
        } else {
            let streamConfig = URLSessionConfiguration.default
            streamConfig.timeoutIntervalForRequest = max(configuration.defaultTimeout, 30)
            streamConfig.timeoutIntervalForResource = max(configuration.defaultTimeout * 3, 90)
            streamConfig.urlCache = nil
            streamConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.streamingSession = URLSession(configuration: streamConfig)
        }
        if let transport {
            self.transport = transport
        } else {
            let sessionConfig = URLSessionConfiguration.default
            sessionConfig.timeoutIntervalForRequest = configuration.defaultTimeout
            sessionConfig.timeoutIntervalForResource = max(configuration.defaultTimeout * 2, 60)
            self.transport = URLSession(configuration: sessionConfig)
        }
        self.sleeper = sleeper ?? { seconds in
            guard seconds > 0 else { return }
            let nanoseconds = UInt64((seconds * 1_000_000_000).rounded())
            try await Task.sleep(nanoseconds: nanoseconds)
        }
        self.nowProvider = nowProvider
        self.randomUnit = randomUnit
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request, handlingTranslationAdmission: false)
    }

    /// The reader handles its own 429 pacing and explicit account verification refusals.
    public func data(
        for request: URLRequest, handlingTranslationAdmission: Bool,
        shouldRetry: (@Sendable () async -> Bool)? = nil
    ) async throws -> (Data, URLResponse) {
        let host = request.url?.host?.lowercased() ?? "unknown"
        let scope = Self.circuitBreakerScope(for: request.url)
        try checkCircuitBreaker(scope: scope, host: host)

        var effectiveRequest = request
        if effectiveRequest.timeoutInterval <= 0 || effectiveRequest.timeoutInterval == Self.foundationDefaultTimeout {
            effectiveRequest.timeoutInterval = configuration.defaultTimeout
        }

        let maxAttempts = configuration.maxRetries + 1
        var attempt = 0

        while attempt < maxAttempts {
            try Task.checkCancellation()
            // A different batch may have been refused during HTTP or network backoff.
            if attempt > 0, let shouldRetry {
                guard await shouldRetry() else { throw CancellationError() }
                try Task.checkCancellation()
            }
            do {
                let (data, response) = try await transport.data(for: effectiveRequest)
                guard let http = response as? HTTPURLResponse else {
                    recordSuccess(scope: scope)
                    return (data, response)
                }

                // HTTP 503 MEMBERSHIP_UNAVAILABLE is an entitlement-verification refusal, not a
                // transport/provider outage: never retry blindly and never poison circuit breakers.
                if http.statusCode == 503,
                   case .membershipUnavailable = EdgeQuotaError.parse(response: http, data: data) {
                    return (data, response)
                }

                if handlingTranslationAdmission, http.statusCode == 503 {
                    let code = EdgeQuotaError.responseCode(from: data)
                    if code == "ACCOUNT_ACCESS_UNAVAILABLE" || code == "QUOTA_LEDGER_UNAVAILABLE"
                        || EdgeQuotaError.hasMembershipUnavailableHeader(http) {
                        return (data, response)
                    }
                }

                if configuration.retryableStatusCodes.contains(http.statusCode),
                   !handlingTranslationAdmission || http.statusCode != 429 {
                    if http.statusCode >= 500 {
                        recordFailure(scope: scope)
                    }
                    if attempt + 1 < maxAttempts {
                        let delay = retryDelay(forAttempt: attempt, response: http)
                        try await sleeper(delay)
                        attempt += 1
                        continue
                    }
                    return (data, response)
                }

                recordSuccess(scope: scope)
                return (data, response)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw urlError
            } catch let urlError as URLError where Self.isOfflineURLError(urlError) {
                // Never retry when genuinely offline and never poison the host circuit breaker
                // (prevents 30s artificial failures immediately after reconnecting).
                throw urlError
            } catch let urlError as URLError where Self.isRetryableURLError(urlError) {
                recordFailure(scope: scope)
                if attempt + 1 < maxAttempts {
                    let delay = retryDelay(forAttempt: attempt, response: nil)
                    try await sleeper(delay)
                    attempt += 1
                    continue
                }
                throw urlError
            } catch {
                throw error
            }
        }

        throw ResilientHTTPClientError.invalidHTTPResponse
    }

    /// Opens a cancellable HTTP byte stream (e.g., SSE translation streaming) governed by the
    /// per-service circuit breaker without bypassing `ResilientHTTPClient` via `URLSession.shared`.
    public func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        let host = request.url?.host?.lowercased() ?? "unknown"
        let scope = Self.circuitBreakerScope(for: request.url)
        try checkCircuitBreaker(scope: scope, host: host)
        try Task.checkCancellation()

        var effectiveRequest = request
        if effectiveRequest.timeoutInterval <= 0 || effectiveRequest.timeoutInterval == Self.foundationDefaultTimeout {
            effectiveRequest.timeoutInterval = max(configuration.defaultTimeout, 30)
        }
        do {
            let (asyncBytes, response) = try await streamingSession.bytes(for: effectiveRequest)
            if let http = response as? HTTPURLResponse, http.statusCode >= 500 {
                if !(http.statusCode == 503 && EdgeQuotaError.hasMembershipUnavailableHeader(http)) {
                    recordFailure(scope: scope)
                }
            } else {
                recordSuccess(scope: scope)
            }
            return (asyncBytes, response)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw urlError
        } catch let urlError as URLError where Self.isOfflineURLError(urlError) {
            throw urlError
        } catch let urlError as URLError where Self.isRetryableURLError(urlError) {
            recordFailure(scope: scope)
            throw urlError
        }
    }

    public func decodeJSON<T: Decodable>(
        _ type: T.Type,
        for request: URLRequest,
        decoder: JSONDecoder = ReaderPodAPIClient.makeDecoder()
    ) async throws -> T {
        let (data, response) = try await data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ResilientHTTPClientError.invalidHTTPResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw ResilientHTTPClientError.httpStatus(statusCode: http.statusCode, body: body)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw ResilientHTTPClientError.decodingFailed(String(describing: error))
        }
    }

    /// Computes an isolated circuit-breaker bucket key so failures on one backend service route
    /// (e.g. `/v1/extract` returning 502 on third-party publisher 403s, or `/v1/reader-audio/audio/transcribe`
    /// failing on long podcast STT) never open the breaker for unrelated services sharing the same
    /// API gateway host (such as `/v1/reader-audio/audio/synthesize`, `/v1/reader-audio/audio/voices`,
    /// `/v1/translations`, `/v1/discover`, or `/v1/co-reader`).
    public static func circuitBreakerScope(for url: URL?) -> String {
        let host = url?.host?.lowercased() ?? "unknown"
        guard let url else { return host }
        let segments = url.pathComponents
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }
            .filter { !$0.isEmpty }
        guard segments.count >= 2,
              segments[0].hasPrefix("v"),
              segments[0].count > 1,
              segments[0].dropFirst().allSatisfy(\.isNumber) else {
            return host
        }
        if segments[1] == "reader-audio", segments.count >= 4, segments[2] == "audio" {
            return "\(host)/\(segments[0])/\(segments[1])/\(segments[3])"
        }
        if segments[1] == "discover", segments.count >= 3 {
            return "\(host)/\(segments[0])/\(segments[1])/\(segments[2])"
        }
        return "\(host)/\(segments[0])/\(segments[1])"
    }

    public func resetCircuitBreaker(forHost host: String? = nil) {
        circuitState.withLock { state in
            if let host {
                let normalizedHost = host.lowercased()
                let prefix = "\(normalizedHost)/"
                for key in Array(state.keys) where key == normalizedHost || key.hasPrefix(prefix) {
                    _ = state.removeValue(forKey: key)
                }
            } else {
                state.removeAll()
            }
        }
    }

    /// Reverts a single circuit-breaker failure increment recorded by `bytes(for:)` once a
    /// streaming consumer inspects the response body and confirms a non-poisoning domain error
    /// (such as `503 MEMBERSHIP_UNAVAILABLE`).
    public func revertCircuitBreakerFailure(for url: URL?) {
        let scope = Self.circuitBreakerScope(for: url)
        circuitState.withLock { state in
            guard var hostState = state[scope] else { return }
            hostState.consecutiveFailures = max(0, hostState.consecutiveFailures - 1)
            if hostState.consecutiveFailures < configuration.circuitBreakerFailureThreshold {
                hostState.openUntil = nil
            }
            if hostState.consecutiveFailures == 0 && hostState.openUntil == nil {
                state.removeValue(forKey: scope)
            } else {
                state[scope] = hostState
            }
        }
    }

    public static func parseRetryAfter(_ rawValue: String?) -> TimeInterval? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if let seconds = Double(trimmed), seconds >= 0 {
            return seconds
        }
        return nil
    }

    private func retryDelay(forAttempt attempt: Int, response: HTTPURLResponse?) -> TimeInterval {
        if let retryAfterHeader = response?.value(forHTTPHeaderField: "Retry-After"),
           let parsed = Self.parseRetryAfter(retryAfterHeader) {
            return min(parsed, configuration.maxBackoffSeconds)
        }

        let exponential = configuration.baseBackoffSeconds * pow(2.0, Double(attempt))
        let capped = min(exponential, configuration.maxBackoffSeconds)
        let jitterRange = capped * configuration.jitterFactor
        let offset = (randomUnit() * 2.0 - 1.0) * jitterRange
        return max(0, min(configuration.maxBackoffSeconds, capped + offset))
    }

    private func checkCircuitBreaker(scope: String, host: String) throws {
        let now = nowProvider()
        let remaining: TimeInterval? = circuitState.withLock { state in
            guard var hostState = state[scope], let openUntil = hostState.openUntil else {
                return nil
            }
            if openUntil > now {
                return openUntil.timeIntervalSince(now)
            }
            // Cooldown elapsed: transition to half-open by allowing the probe request.
            hostState.openUntil = nil
            state[scope] = hostState
            return nil
        }
        if let remaining {
            throw ResilientHTTPClientError.circuitBreakerOpen(host: host, retryAfter: remaining)
        }
    }

    private func recordSuccess(scope: String) {
        circuitState.withLock { state in
            _ = state.removeValue(forKey: scope)
        }
    }

    private func recordFailure(scope: String) {
        let now = nowProvider()
        circuitState.withLock { state in
            var hostState = state[scope] ?? HostCircuitState()
            hostState.consecutiveFailures += 1
            if hostState.consecutiveFailures >= configuration.circuitBreakerFailureThreshold {
                hostState.openUntil = now.addingTimeInterval(configuration.circuitBreakerCooldownSeconds)
            }
            state[scope] = hostState
        }
    }

    private static func isOfflineURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet,
             .dataNotAllowed,
             .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    private static func isRetryableURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .resourceUnavailable:
            return true
        default:
            return false
        }
    }
}

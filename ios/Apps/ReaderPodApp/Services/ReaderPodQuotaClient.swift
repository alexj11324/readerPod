import Foundation
import os
import ReaderPodCore

/// Authenticated Edge quota status client consuming `GET /v1/quota/me` via `ResilientHTTPClient`
/// and mapping HTTP `402`/`429` quota & rate-limit responses into calm, user-safe `EdgeQuotaError`s.
public struct ReaderPodQuotaClient: Sendable {
    public static let shared = ReaderPodQuotaClient()

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "ReaderPodQuotaClient")

    private let httpClient: ResilientHTTPClient
    private let baseURLProvider: @Sendable () -> URL
    private let tokenProvider: any AuthTokenProvider

    public init(
        httpClient: ResilientHTTPClient = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 12,
                maxRetries: 1,
                retryableStatusCodes: [502, 503, 504]
            ),
            transport: ReaderPodURLSessions.api,
            streamingSession: ReaderPodURLSessions.api
        ),
        baseURLProvider: @escaping @Sendable () -> URL = { LiveServicesManager.apiBaseURL },
        tokenProvider: any AuthTokenProvider = ClerkAuthTokenProvider()
    ) {
        self.httpClient = httpClient
        self.baseURLProvider = baseURLProvider
        self.tokenProvider = tokenProvider
    }

    /// Fetches the current account's Edge quota & trial ledger snapshot from `GET /v1/quota/me`.
    ///
    /// - Parameter allowAnonymous: When `false` (default), fails closed with
    ///   `QuotaStatusFetchError.unauthenticated` if no active Clerk session token is available
    ///   instead of silently degrading a signed-in user to anonymous IP quota.
    public func fetchQuotaStatus(allowAnonymous: Bool = false) async throws -> UserQuotaStatusDTO {
        guard let endpoint = QuotaResponseParser.quotaStatusEndpoint(baseURL: baseURLProvider()) else {
            throw QuotaStatusFetchError.invalidEndpoint
        }

        let bearerToken = try await resolveBearerToken()
        if bearerToken == nil && !allowAnonymous {
            throw QuotaStatusFetchError.unauthenticated
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await httpClient.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let resilientError as ResilientHTTPClientError {
            if let quotaError = EdgeQuotaError.parse(resilientError: resilientError) {
                throw QuotaStatusFetchError.quota(quotaError)
            }
            Self.logger.debug("Quota status request failed: \(String(describing: resilientError), privacy: .public)")
            throw resilientError
        } catch {
            Self.logger.debug("Quota status transport error: \(error.localizedDescription, privacy: .public)")
            throw error
        }

        do {
            return try QuotaResponseParser.parseQuotaStatusResponse(data: data, response: response)
        } catch let fetchError as QuotaStatusFetchError {
            if case .endpointUnavailable = fetchError {
                Self.logger.debug("Edge /v1/quota/me endpoint is not enabled on this deployment yet.")
            }
            throw fetchError
        }
    }

    /// Maps an HTTP `402` or `429` response from any Edge AI/TTS/translation endpoint into a calm `EdgeQuotaError`.
    public func parseQuotaError(response: HTTPURLResponse, data: Data?) -> EdgeQuotaError? {
        EdgeQuotaError.parse(response: response, data: data)
    }

    public static func parseQuotaError(response: HTTPURLResponse, data: Data?) -> EdgeQuotaError? {
        EdgeQuotaError.parse(response: response, data: data)
    }

    public static func parseQuotaError(
        statusCode: Int,
        data: Data?,
        retryAfterHeader: String? = nil
    ) -> EdgeQuotaError? {
        EdgeQuotaError.parse(statusCode: statusCode, data: data, retryAfterHeader: retryAfterHeader)
    }

    public static func parseQuotaError(from error: any Error) -> EdgeQuotaError? {
        EdgeQuotaError.parse(error: error)
    }

    private func resolveBearerToken() async throws -> String? {
        do {
            guard let raw = try await tokenProvider.bearerToken() else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.debug("Unable to retrieve Clerk session token for quota fetch: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

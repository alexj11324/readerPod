import Foundation
import ReaderPodCore

// MARK: - App-Layer Conformances to CoreErrorCategorizable SSOT

extension IntegrationsError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .readerPodSignInRequired, .missingCredentials:
            return .unauthorized
        case .serverError(let statusCode, let message):
            if statusCode == 503,
               message.uppercased().contains("MEMBERSHIP_UNAVAILABLE") {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                return .membershipUnavailable(serverMessage: trimmed.isEmpty ? nil : trimmed)
            }
            return .fromHTTPStatus(statusCode)
        case .invalidResponse:
            return .decodeFailed
        case .invalidKindleEmail, .invalidEndpoint, .relayUnconfigured:
            return .serverUnavailable(statusCode: nil)
        }
    }
}

extension ExtractionError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .httpStatus(let code):
            return .fromHTTPStatus(code)
        case .emptyResponse, .unreadableContent:
            return .decodeFailed
        case .networkFailure(let detail):
            let lower = detail.lowercased()
            if lower.contains("cancel") {
                return .cancelled
            }
            if lower.contains("timed out") || lower.contains("timeout") {
                return .timedOut
            }
            return isDeviceOffline ? .offline : .connectionInterrupted
        case .invalidURL:
            return .serverUnavailable(statusCode: nil)
        }
    }
}

extension RSSFeedFetcherError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .httpError(let status):
            return .fromHTTPStatus(status)
        case .parseFailed:
            return .decodeFailed
        case .invalidURL:
            return .serverUnavailable(statusCode: nil)
        case .categorized(let category, let upstreamStatus, let retryAfterSeconds, _):
            switch category {
            case .cancelled:
                return .cancelled
            case .offline:
                return .offline
            case .timeout:
                return .timedOut
            case .http401, .http403:
                return .unauthorized
            case .http429:
                return .rateLimited(retryAfter: retryAfterSeconds.map(TimeInterval.init))
            case .http5xx, .http404, .httpOther:
                return .serverUnavailable(statusCode: upstreamStatus)
            case .parseFailed, .decodeFailed, .invalidMIME:
                return .decodeFailed
            case .invalidURL, .unsafeURL, .noFeedFound, .payloadTooLarge, .unknown:
                return .serverUnavailable(statusCode: upstreamStatus)
            }
        }
    }
}

extension FolioError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .cancelled:
            return .cancelled
        case .timedOut:
            return .timedOut
        case .rateLimited:
            return .rateLimited(retryAfter: nil)
        case .serverError(let code):
            return code > 0 ? .fromHTTPStatus(code) : .serverUnavailable(statusCode: nil)
        case .networkUnavailable:
            return isDeviceOffline ? .offline : .connectionInterrupted
        case .offline:
            return .offline
        case .connectivityRestored:
            return .connectionInterrupted
        case .emptyArticle:
            return .decodeFailed
        case .signInRequired:
            return .unauthorized
        case .requestDeclined, .planChanged:
            return .serverUnavailable(statusCode: nil)
        case .accountVerificationUnavailable, .quotaVerificationUnavailable:
            return .serverUnavailable(statusCode: 503)
        case .admission(let quota, _):
            return quota.toAppNetworkErrorCategory(isDeviceOffline: isDeviceOffline)
        }
    }
}

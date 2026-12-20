import Foundation

/// Protocol adopted by typed domain errors so `AppNetworkErrorCategory.classify(_:isDeviceOffline:)`
/// can map them into the canonical user-facing error taxonomy without losing HTTP status codes
/// or conflating server/timeout/decode failures with offline state.
public protocol CoreErrorCategorizable: Error {
    func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory
}

/// Surface context used to tailor user-facing titles, descriptions, and cached-content notices
/// while strictly preserving honest non-offline wording and SF Symbols.
public enum AppNetworkErrorContext: String, CaseIterable, Equatable, Hashable, Sendable {
    case general
    case discover
    case directory
    case feeds
    case queue
    case audio
    case folioMemory
    case apiTokens
    case author
    case gmail
    case hackerNews
    case voices
}

/// Localized, honest UI presentation for an `AppNetworkErrorCategory`.
public struct AppNetworkErrorPresentation: Equatable, Sendable {
    public let title: String
    public let message: String
    public let cachedNotice: String
    public let systemImage: String
    public let shouldPresent: Bool
    public let isRetryable: Bool
    public let requiresSignIn: Bool

    public init(
        title: String,
        message: String,
        cachedNotice: String,
        systemImage: String,
        shouldPresent: Bool,
        isRetryable: Bool,
        requiresSignIn: Bool
    ) {
        self.title = title
        self.message = message
        self.cachedNotice = cachedNotice
        self.systemImage = systemImage
        self.shouldPresent = shouldPresent
        self.isRetryable = isRetryable
        self.requiresSignIn = requiresSignIn
    }
}

/// Single source of truth for classifying network, HTTP, cancellation, and membership failures
/// across ReaderPodCore and ReaderPodApp.
///
/// Guarantees:
/// - `.cancelled` (`shouldPresentToUser == false`) matches `Task.isCancelled`, `CancellationError`,
///   `URLError.cancelled`, and `NSURLErrorCancelled`.
/// - `.offline` is ONLY returned for genuine offline errors (`notConnectedToInternet`, `dataNotAllowed`,
///   `internationalRoamingOff`) or transport errors while `isDeviceOffline == true`.
///   It is NEVER returned for raw `-1005` while online, HTTP 5xx, 401/403, 429, timeouts, or decode errors.
/// - `wifi.slash` is ONLY used for `.offline`.
public enum AppNetworkErrorCategory: Error, Equatable, Hashable, Sendable {
    case cancelled
    case offline
    case timedOut
    case unauthorized
    case membershipUnavailable(serverMessage: String?)
    case rateLimited(retryAfter: TimeInterval?)
    case serverUnavailable(statusCode: Int?)
    case decodeFailed
    case connectionInterrupted

    /// Whether this failure should be surfaced to the user. Always `false` for `.cancelled`.
    public var shouldPresentToUser: Bool {
        self != .cancelled
    }

    public var isOffline: Bool {
        self == .offline
    }

    public var isCancelled: Bool {
        self == .cancelled
    }

    public var isRetryable: Bool {
        switch self {
        case .cancelled, .unauthorized:
            return false
        case .offline,
             .timedOut,
             .membershipUnavailable,
             .rateLimited,
             .serverUnavailable,
             .decodeFailed,
             .connectionInterrupted:
            return true
        }
    }

    public var systemImage: String {
        switch self {
        case .cancelled:
            return ""
        case .offline:
            return "wifi.slash"
        case .timedOut, .rateLimited:
            return "clock.badge.exclamationmark"
        case .unauthorized:
            return "person.crop.circle.badge.exclamationmark"
        case .membershipUnavailable, .serverUnavailable, .decodeFailed, .connectionInterrupted:
            return "exclamationmark.icloud"
        }
    }

    /// Returns `true` when `error` represents task or URLSession cancellation.
    public static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let category = error as? AppNetworkErrorCategory, category == .cancelled {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        return false
    }

    /// Maps an HTTP status code (and optional retry-after interval) into an honest category.
    /// Never maps any HTTP status code to `.offline`.
    public static func fromHTTPStatus(
        _ statusCode: Int,
        retryAfter: TimeInterval? = nil
    ) -> AppNetworkErrorCategory {
        switch statusCode {
        case 401, 403:
            return .unauthorized
        case 408, 504:
            return .timedOut
        case 429:
            return .rateLimited(retryAfter: retryAfter)
        case 500...599:
            return .serverUnavailable(statusCode: statusCode)
        default:
            return .serverUnavailable(statusCode: statusCode)
        }
    }

    /// Classifies any Swift/Foundation/ReaderPod error into the canonical `AppNetworkErrorCategory`.
    public static func classify(
        _ error: any Error,
        isDeviceOffline: Bool = false
    ) -> AppNetworkErrorCategory {
        if Task.isCancelled || isCancellation(error) {
            return .cancelled
        }
        if let existing = error as? AppNetworkErrorCategory {
            return existing
        }
        if let quotaError = error as? EdgeQuotaError {
            return quotaError.toAppNetworkErrorCategory(isDeviceOffline: isDeviceOffline)
        }
        if let categorizable = error as? any CoreErrorCategorizable {
            return categorizable.toAppNetworkErrorCategory(isDeviceOffline: isDeviceOffline)
        }
        if let urlError = error as? URLError {
            return classifyURLErrorCode(urlError.code, isDeviceOffline: isDeviceOffline)
        }
        if error is DecodingError {
            return .decodeFailed
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            return classifyURLErrorCode(code, isDeviceOffline: isDeviceOffline)
        }
        return .serverUnavailable(statusCode: nil)
    }

    private static func classifyURLErrorCode(
        _ code: URLError.Code,
        isDeviceOffline: Bool
    ) -> AppNetworkErrorCategory {
        switch code {
        case .cancelled:
            return .cancelled
        case .notConnectedToInternet,
             .dataNotAllowed,
             .internationalRoamingOff:
            return .offline
        case .timedOut:
            return .timedOut
        case .userAuthenticationRequired,
             .userCancelledAuthentication:
            return .unauthorized
        case .cannotDecodeRawData,
             .cannotDecodeContentData,
             .cannotParseResponse:
            return .decodeFailed
        case .badServerResponse,
             .badURL,
             .unsupportedURL,
             .zeroByteResource:
            return .serverUnavailable(statusCode: nil)
        case .networkConnectionLost,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .resourceUnavailable,
             .callIsActive,
             .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return isDeviceOffline ? .offline : .connectionInterrupted
        default:
            return isDeviceOffline ? .offline : .connectionInterrupted
        }
    }

    /// Converts to `FeedRefreshErrorCategory` for feed state machines & media placeholders.
    public var feedRefreshCategory: FeedRefreshErrorCategory {
        switch self {
        case .cancelled:
            return .cancelled
        case .offline:
            return .offline
        case .timedOut:
            return .timeout
        case .unauthorized:
            return .http401
        case .rateLimited:
            return .http429
        case .membershipUnavailable:
            return .http5xx
        case .serverUnavailable(let statusCode):
            if let statusCode {
                return FeedRefreshErrorCategory.fromHTTPStatus(statusCode)
            }
            return .http5xx
        case .decodeFailed:
            return .decodeFailed
        case .connectionInterrupted:
            return .unknown
        }
    }

    /// Returns localized, honest UI copy and SF Symbol for the given feature surface.
    public func presentation(context: AppNetworkErrorContext = .general) -> AppNetworkErrorPresentation {
        switch self {
        case .cancelled:
            return AppNetworkErrorPresentation(
                title: "",
                message: "",
                cachedNotice: "",
                systemImage: "",
                shouldPresent: false,
                isRetryable: false,
                requiresSignIn: false
            )

        case .offline:
            let message: String
            switch context {
            case .discover:
                message = String(localized: "Connect to the internet to load Discover.", bundle: .module, comment: "Offline empty-state description for Discover")
            case .directory:
                message = String(localized: "Connect to the internet to browse and follow feeds, writers, and podcasts.", bundle: .module, comment: "Offline empty-state description for Feed Directory")
            case .feeds:
                message = String(localized: "Connect to the internet to refresh your feeds.", bundle: .module, comment: "Offline error description for Feeds refresh")
            case .audio:
                message = String(localized: "Connect to the internet to stream audio.", bundle: .module, comment: "Offline error description for audio playback")
            case .voices:
                message = String(localized: "Connect to the internet to load voices.", bundle: .module, comment: "Offline error description for voice catalog")
            case .folioMemory, .apiTokens, .author, .gmail, .hackerNews, .queue, .general:
                message = String(localized: "Connect to the internet and try again.", bundle: .module, comment: "Generic offline error description")
            }

            let cachedNotice: String
            switch context {
            case .discover:
                cachedNotice = String(localized: "Offline — showing cached Discover feed.", bundle: .module, comment: "Toast notice when offline while viewing cached Discover feed")
            case .directory:
                cachedNotice = String(localized: "Offline · Showing saved sources", bundle: .module, comment: "Banner notice when offline while viewing cached source directory")
            default:
                cachedNotice = String(localized: "Offline · Showing saved content", bundle: .module, comment: "Generic banner notice when offline while viewing cached content")
            }

            return AppNetworkErrorPresentation(
                title: String(localized: "You're Offline", bundle: .module, comment: "Title when device is offline"),
                message: message,
                cachedNotice: cachedNotice,
                systemImage: "wifi.slash",
                shouldPresent: true,
                isRetryable: true,
                requiresSignIn: false
            )

        case .timedOut:
            let message: String
            switch context {
            case .discover:
                message = String(localized: "Discover took too long to respond. Pull down or tap Try Again.", bundle: .module, comment: "Timeout error description for Discover")
            case .directory:
                message = String(localized: "The source directory took too long to respond. Please try again.", bundle: .module, comment: "Timeout error description for Feed Directory")
            case .feeds:
                message = String(localized: "Refreshing took too long to respond. Please try again.", bundle: .module, comment: "Timeout error description for Feeds refresh")
            case .folioMemory:
                message = String(localized: "Loading Folio Memory took too long to respond. Please try again.", bundle: .module, comment: "Timeout error description for Folio Memory")
            case .apiTokens:
                message = String(localized: "Loading API tokens took too long to respond. Please try again.", bundle: .module, comment: "Timeout error description for API tokens")
            case .gmail:
                message = String(localized: "Gmail took too long to respond. Please try again.", bundle: .module, comment: "Timeout error description for Gmail sync")
            case .voices:
                message = String(localized: "Loading voices took too long to respond. Please try again.", bundle: .module, comment: "Timeout error description for voice catalog")
            default:
                message = String(localized: "The server took too long to respond. Please try again.", bundle: .module, comment: "Generic timeout error description")
            }

            let cachedNotice: String
            switch context {
            case .discover:
                cachedNotice = String(localized: "Discover timed out — showing cached feed.", bundle: .module, comment: "Toast notice when Discover refresh times out with cached items visible")
            case .directory:
                cachedNotice = String(localized: "Directory timed out · Showing saved sources", bundle: .module, comment: "Banner notice when directory refresh times out with saved sources visible")
            default:
                cachedNotice = String(localized: "Request timed out · Showing saved content", bundle: .module, comment: "Generic banner notice when refresh times out with cached content visible")
            }

            return AppNetworkErrorPresentation(
                title: String(localized: "Request Timed Out", bundle: .module, comment: "Title when a network request times out"),
                message: message,
                cachedNotice: cachedNotice,
                systemImage: "clock.badge.exclamationmark",
                shouldPresent: true,
                isRetryable: true,
                requiresSignIn: false
            )

        case .unauthorized:
            let cachedNotice: String
            switch context {
            case .discover:
                cachedNotice = String(localized: "Session expired — sign in to refresh Discover.", bundle: .module, comment: "Toast notice when Discover refresh fails due to expired session")
            case .directory:
                cachedNotice = String(localized: "Session expired · Showing saved sources", bundle: .module, comment: "Banner notice when source directory refresh fails due to expired session")
            default:
                cachedNotice = String(localized: "Session expired · Sign in to refresh", bundle: .module, comment: "Generic banner notice when refresh fails due to expired session")
            }

            return AppNetworkErrorPresentation(
                title: String(localized: "Sign In Required", bundle: .module, comment: "Title when authentication is required or expired"),
                message: String(localized: "Your session expired. Sign in again to continue.", bundle: .module, comment: "Message when authentication expired"),
                cachedNotice: cachedNotice,
                systemImage: "person.crop.circle.badge.exclamationmark",
                shouldPresent: true,
                isRetryable: false,
                requiresSignIn: true
            )

        case .membershipUnavailable:
            return AppNetworkErrorPresentation(
                title: String(localized: "Membership Verification Unavailable", bundle: .module, comment: "Alert title when membership verification service is temporarily unavailable"),
                message: String(localized: "We couldn't verify your membership status right now. Please try again in a moment.", bundle: .module, comment: "Error message when membership verification service is temporarily unavailable"),
                cachedNotice: String(localized: "Membership check unavailable · Showing saved content", bundle: .module, comment: "Banner notice when membership verification is temporarily unavailable"),
                systemImage: "exclamationmark.icloud",
                shouldPresent: true,
                isRetryable: true,
                requiresSignIn: false
            )

        case .rateLimited:
            let cachedNotice: String
            switch context {
            case .discover:
                cachedNotice = String(localized: "Rate limited — showing cached Discover feed.", bundle: .module, comment: "Toast notice when Discover refresh is rate limited")
            case .directory:
                cachedNotice = String(localized: "Temporarily rate limited · Showing saved sources", bundle: .module, comment: "Banner notice when source directory refresh is rate limited")
            default:
                cachedNotice = String(localized: "Temporarily rate limited · Showing saved content", bundle: .module, comment: "Generic banner notice when refresh is rate limited")
            }

            return AppNetworkErrorPresentation(
                title: String(localized: "Too Many Requests", bundle: .module, comment: "Alert title when requests are temporarily rate limited"),
                message: String(localized: "You're making requests a little too quickly. Please wait a moment and try again.", bundle: .module, comment: "Rate limit message without an explicit retry delay"),
                cachedNotice: cachedNotice,
                systemImage: "clock.badge.exclamationmark",
                shouldPresent: true,
                isRetryable: true,
                requiresSignIn: false
            )

        case .serverUnavailable:
            let title: String
            switch context {
            case .discover:
                title = String(localized: "Discover Temporarily Unavailable", bundle: .module, comment: "Title when Discover service is temporarily unavailable")
            case .directory:
                title = String(localized: "Couldn't Load Sources", bundle: .module, comment: "Title when source directory cannot be loaded")
            case .voices:
                title = String(localized: "Couldn't Load Voices", bundle: .module, comment: "Title when voice catalog cannot be loaded")
            case .author:
                title = String(localized: "Couldn't Load Articles", bundle: .module, comment: "Title when author articles cannot be loaded")
            case .gmail:
                title = String(localized: "Couldn't Reach Gmail", bundle: .module, comment: "Title when Gmail sync cannot be reached")
            default:
                title = String(localized: "Service Temporarily Unavailable", bundle: .module, comment: "Generic title when backend service is temporarily unavailable")
            }

            let message: String
            switch context {
            case .discover:
                message = String(localized: "Discover is temporarily unavailable. Pull down or tap Try Again.", bundle: .module, comment: "Server error description for Discover")
            case .directory:
                message = String(localized: "The live source directory is temporarily unavailable. Please try again shortly.", bundle: .module, comment: "Server error description for Feed Directory")
            case .feeds:
                message = String(localized: "The feed service is temporarily unavailable. Please try again shortly.", bundle: .module, comment: "Server error description for Feeds")
            case .folioMemory:
                message = String(localized: "Folio Memory is temporarily unavailable. Please try again shortly.", bundle: .module, comment: "Server error description for Folio Memory")
            case .apiTokens:
                message = String(localized: "API token service is temporarily unavailable. Please try again shortly.", bundle: .module, comment: "Server error description for API tokens")
            case .gmail:
                message = String(localized: "Gmail sync is temporarily unavailable. Please try again shortly.", bundle: .module, comment: "Server error description for Gmail sync")
            case .voices:
                message = String(localized: "Voice catalog is temporarily unavailable. Please try again shortly.", bundle: .module, comment: "Server error description for voice catalog")
            default:
                message = String(localized: "ReaderPod is temporarily unavailable. Please try again shortly.", bundle: .module, comment: "Generic server unavailable error description")
            }

            let cachedNotice: String
            switch context {
            case .discover:
                cachedNotice = String(localized: "Discover unavailable — showing cached feed.", bundle: .module, comment: "Toast notice when Discover server is unavailable while cached feed is visible")
            case .directory:
                cachedNotice = String(localized: "Directory unavailable · Showing saved sources", bundle: .module, comment: "Banner notice when source directory server is unavailable while saved sources are visible")
            default:
                cachedNotice = String(localized: "Service unavailable · Showing saved content", bundle: .module, comment: "Generic banner notice when service is unavailable while saved content is visible")
            }

            return AppNetworkErrorPresentation(
                title: title,
                message: message,
                cachedNotice: cachedNotice,
                systemImage: "exclamationmark.icloud",
                shouldPresent: true,
                isRetryable: true,
                requiresSignIn: false
            )

        case .decodeFailed:
            let cachedNotice: String
            switch context {
            case .discover:
                cachedNotice = String(localized: "Couldn't refresh Discover — showing cached feed.", bundle: .module, comment: "Toast notice when Discover response decoding fails with cached feed visible")
            case .directory:
                cachedNotice = String(localized: "Couldn't refresh directory · Showing saved sources", bundle: .module, comment: "Banner notice when directory response decoding fails with saved sources visible")
            default:
                cachedNotice = String(localized: "Couldn't refresh · Showing saved content", bundle: .module, comment: "Generic banner notice when response decoding fails with saved content visible")
            }

            return AppNetworkErrorPresentation(
                title: String(localized: "Unexpected Response", bundle: .module, comment: "Title when server response could not be decoded"),
                message: String(localized: "We received an unexpected response from the server. Please try again.", bundle: .module, comment: "Error description when server response could not be decoded"),
                cachedNotice: cachedNotice,
                systemImage: "exclamationmark.icloud",
                shouldPresent: true,
                isRetryable: true,
                requiresSignIn: false
            )

        case .connectionInterrupted:
            let message: String
            switch context {
            case .discover:
                message = String(localized: "The connection was interrupted while loading Discover. Please try again.", bundle: .module, comment: "Connection interrupted error description for Discover")
            case .directory:
                message = String(localized: "The connection was interrupted while loading sources. Please try again.", bundle: .module, comment: "Connection interrupted error description for Feed Directory")
            default:
                message = String(localized: "The connection was interrupted. Please try again.", bundle: .module, comment: "Generic connection interrupted error description")
            }

            let cachedNotice: String
            switch context {
            case .discover:
                cachedNotice = String(localized: "Connection interrupted — showing cached Discover feed.", bundle: .module, comment: "Toast notice when Discover connection is interrupted with cached feed visible")
            case .directory:
                cachedNotice = String(localized: "Connection interrupted · Showing saved sources", bundle: .module, comment: "Banner notice when directory connection is interrupted with saved sources visible")
            default:
                cachedNotice = String(localized: "Connection interrupted · Showing saved content", bundle: .module, comment: "Generic banner notice when connection is interrupted with saved content visible")
            }

            return AppNetworkErrorPresentation(
                title: String(localized: "Connection Interrupted", bundle: .module, comment: "Title when an in-flight network connection drops while online"),
                message: message,
                cachedNotice: cachedNotice,
                systemImage: "exclamationmark.icloud",
                shouldPresent: true,
                isRetryable: true,
                requiresSignIn: false
            )
        }
    }
}

// MARK: - Core Error Conformances

extension ReaderPodAPIError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .missingAuthToken:
            return .unauthorized
        case .serverError(let statusCode, let envelope):
            if statusCode == 503,
               envelope.code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "MEMBERSHIP_UNAVAILABLE" {
                let message = envelope.message.trimmingCharacters(in: .whitespacesAndNewlines)
                return .membershipUnavailable(serverMessage: message.isEmpty ? nil : message)
            }
            return .fromHTTPStatus(statusCode)
        case .unexpectedStatusCode(let statusCode, let body):
            if statusCode == 503,
               case .membershipUnavailable(let serverMessage) = EdgeQuotaError.parse(
                statusCode: statusCode,
                data: Data(body.utf8)
               ) {
                return .membershipUnavailable(serverMessage: serverMessage)
            }
            return .fromHTTPStatus(statusCode)
        case .decodingFailed:
            return .decodeFailed
        case .invalidHTTPResponse, .invalidURL, .invalidIdempotencyKey:
            return .serverUnavailable(statusCode: nil)
        }
    }
}

extension ResilientHTTPClientError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .circuitBreakerOpen:
            return .serverUnavailable(statusCode: 503)
        case .invalidHTTPResponse:
            return .serverUnavailable(statusCode: nil)
        case .httpStatus(let statusCode, let body):
            if statusCode == 503,
               case .membershipUnavailable(let serverMessage) = EdgeQuotaError.parse(
                statusCode: statusCode,
                data: Data(body.utf8)
               ) {
                return .membershipUnavailable(serverMessage: serverMessage)
            }
            return .fromHTTPStatus(statusCode)
        case .decodingFailed:
            return .decodeFailed
        }
    }
}

extension EdgeQuotaError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .membershipUnavailable(let serverMessage):
            return .membershipUnavailable(serverMessage: serverMessage)
        case .rateLimited(let seconds, _, _):
            return .rateLimited(retryAfter: seconds.map(TimeInterval.init))
        case .quotaExceeded(_, _, _, let seconds, _, _):
            return .rateLimited(retryAfter: seconds.map(TimeInterval.init))
        case .tierRequired:
            return .unauthorized
        }
    }
}

extension StreamingMP3Error: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .httpStatus(let statusCode):
            return .fromHTTPStatus(statusCode)
        case .invalidHTTPResponse, .rejectedResponseHeader, .emptyAudioStream:
            return .serverUnavailable(statusCode: nil)
        case .audioFileStreamOpenFailed, .parseFailed, .converterCreationFailed, .engineStartFailed:
            return .decodeFailed
        }
    }
}

extension QuotaStatusFetchError: CoreErrorCategorizable {
    public func toAppNetworkErrorCategory(isDeviceOffline: Bool) -> AppNetworkErrorCategory {
        switch self {
        case .unauthenticated, .unauthorized:
            return .unauthorized
        case .quota(let quotaError):
            return quotaError.toAppNetworkErrorCategory(isDeviceOffline: isDeviceOffline)
        case .serviceUnavailable(let statusCode):
            return .serverUnavailable(statusCode: statusCode)
        case .invalidEndpoint, .invalidHTTPResponse, .endpointUnavailable:
            return .serverUnavailable(statusCode: nil)
        case .decodingFailed:
            return .decodeFailed
        }
    }
}

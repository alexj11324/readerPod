import AuthenticationServices
import ClerkKit
import Foundation
import os
import PostHog
import ReaderPodCore
import RevenueCat
import Security
import StoreKit
#if canImport(UIKit)
import UIKit
#endif

private struct PostHogReliabilityTelemetrySink: ReliabilityTelemetrySink {
    func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
        LiveServicesManager.enqueuePostHogCapture(event: event, properties: properties)
    }
}

/// Nonisolated bridge for PostHog completion callbacks invoked on PostHog's internal background serial queue.
/// Calling `PostHogSDK.shared.reloadFeatureFlags(_:)` directly inside a `@MainActor` type causes Swift 6 to infer
/// `@MainActor` isolation on the callback closure and trap with `_dispatch_assert_queue_fail` (`SIGTRAP`).
private enum PostHogBackgroundCallbackBridge {
    nonisolated static func reloadFeatureFlags(
        on queue: DispatchQueue,
        afterReload: @escaping @Sendable () -> Void
    ) {
        queue.async {
            PostHogSDK.shared.reloadFeatureFlags {
                afterReload()
            }
        }
    }

    nonisolated static func identifyAndReloadFeatureFlags(
        userID: String,
        on queue: DispatchQueue,
        afterReload: @escaping @Sendable () -> Void
    ) {
        queue.async {
            PostHogSDK.shared.identify(userID)
            PostHogSDK.shared.reloadFeatureFlags {
                afterReload()
            }
        }
    }
}

/// Configures live Clerk, RevenueCat, and PostHog SDKs from Info.plist keys (zero hardcoded secrets in Swift).
@MainActor
public enum LiveServicesManager {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveServicesManager")
    private static let purchasesLogger = Logger(subsystem: "app.readerpod.ios", category: "Purchases")
    private static var isConfigured = false
    private static var isClerkConfigured = false
    private static var isPostHogConfigured = false
    private static var featureFlagOverrides: [ReaderPodFeatureFlag: Bool] = [:]
    private static var featureFlagPayloadOverrides: [ReaderPodFeatureFlag: Data] = [:]
    private nonisolated static let postHogFeatureFlagCache = FeatureFlagCache()
    private static let accountEmailDefaultsKey = "readerpod.account.email"
    private static let telemetryOptOutDefaultsKey = "readerpod.telemetry.opted_out"

    /// Thread-safe gate + serial `.default`-QoS queue so `PostHogSDK.shared.capture` NEVER runs
    /// synchronously on `@MainActor` (User-interactive QoS) and cannot trigger QoS priority inversions
    /// against PostHog's internal `.default`-QoS storage/flush queues.
    private nonisolated static let postHogCaptureGate = OSAllocatedUnfairLock<(configured: Bool, enabled: Bool)>(
        initialState: (false, true)
    )
    private nonisolated static let postHogDispatchQueue = DispatchQueue(
        label: "app.readerpod.telemetry.posthog",
        qos: .default
    )

    /// Privacy-safe, bounded, monotonic-clock reliability telemetry emitter reusing the existing PostHog SDK.
    /// High-frequency image events use a lower 25% deterministic sample rate and isolated 40/min bucket
    /// so scrolling can never starve core reader/feed/source lifecycle events.
    public nonisolated static let reliabilityTelemetry = ReliabilityTelemetryEmitter(
        sink: PostHogReliabilityTelemetrySink(),
        context: .fallback,
        configuration: ReliabilityTelemetryConfiguration(
            isEnabled: true,
            defaultSampleRate: 1.0,
            imageSampleRate: 0.25,
            maxQueuedEvents: 128,
            maxEventsPerMinute: 120,
            maxImageEventsPerMinute: 40,
            deliverSynchronously: false
        )
    )

    nonisolated static func enqueuePostHogCapture(
        event: String,
        properties: [String: ReliabilityPropertyValue]
    ) {
        postHogDispatchQueue.async {
            let allowed = postHogCaptureGate.withLock { $0.configured && $0.enabled }
            guard allowed else { return }
            var bridged: [String: Any] = [:]
            bridged.reserveCapacity(properties.count)
            for (key, value) in properties {
                bridged[key] = value.rawFoundationValue
            }
            PostHogSDK.shared.capture(event, properties: bridged)
        }
    }

    public enum PurchaseConfigurationError: LocalizedError, Equatable, Sendable {
        case notConfigured
        case packageUnavailable
        case subscriptionUnverified

        public var errorDescription: String? {
            switch self {
            case .notConfigured:
                return String(localized: "Subscriptions are not configured in this build yet.")
            case .packageUnavailable:
                return String(localized: "The selected subscription plan is not currently available.")
            case .subscriptionUnverified:
                return String(localized: "We couldn’t verify your subscription. Check your status before trying to subscribe again.")
            }
        }
    }

    public enum ProPurchaseError: LocalizedError, Equatable, Sendable {
        case notConfigured
        case noOfferingAvailable
        case packageUnavailable

        public var errorDescription: String? {
            switch self {
            case .notConfigured:
                return String(localized: "Subscriptions are not configured in this build yet.")
            case .noOfferingAvailable:
                return String(localized: "Subscription plans are currently unavailable. Please try again later.")
            case .packageUnavailable:
                return String(localized: "The selected subscription plan is not currently available.")
            }
        }
    }

    public enum AccountActionError: LocalizedError {
        case notConfigured
        case notSignedIn

        public var errorDescription: String? {
            switch self {
            case .notConfigured:
                return String(localized: "Authentication is not configured in this build yet.")
            case .notSignedIn:
                return String(localized: "You must be signed in to manage this account.")
            }
        }
    }

    public enum AccountAuthError: LocalizedError, Equatable, Sendable {
        case incompleteSignIn(status: String, provider: String)
        case incompleteSignUp(
            status: String,
            missingFields: [String],
            unverifiedFields: [String],
            provider: String
        )
        case sessionNotEstablished(provider: String)
        case sessionPendingTasks(provider: String)

        private static func localizedProviderName(_ provider: String) -> String {
            provider == "Email" ? String(localized: "Email") : provider
        }

        public var errorDescription: String? {
            switch self {
            case .incompleteSignIn(let status, let provider):
                let displayProvider = Self.localizedProviderName(provider)
                switch status {
                case "needs_identifier":
                    return String(localized: "Please enter your email address to continue signing in with \(displayProvider).")
                case "needs_first_factor":
                    return String(localized: "\(displayProvider) sign-in requires an additional verification step before continuing. Please try again.")
                case "needs_second_factor":
                    return String(localized: "Two-factor verification is required for this account. Try another sign-in method or update your account security settings.")
                case "needs_new_password":
                    return String(localized: "This account requires a password reset before signing in.")
                case "needs_client_trust":
                    return String(localized: "Additional device verification is required before signing in on this device. Please try again.")
                default:
                    return String(localized: "\(displayProvider) sign-in did not finish. Please try again.")
                }
            case .incompleteSignUp(let status, let missingFields, let unverifiedFields, let provider):
                let displayProvider = Self.localizedProviderName(provider)
                if status == "abandoned" {
                    return String(localized: "Your \(displayProvider) sign-up session expired. Please start again.")
                }
                if !missingFields.isEmpty {
                    let list = missingFields.formatted(.list(type: .and))
                    if provider == "Email" {
                        return String(localized: "Account creation with \(displayProvider) couldn't finish because additional profile information is required (\(list)). Please try another sign-in method.")
                    }
                    return String(localized: "Account creation with \(displayProvider) couldn't finish because additional profile information is required (\(list)). Try signing in with Email instead.")
                }
                if !unverifiedFields.isEmpty {
                    let list = unverifiedFields.formatted(.list(type: .and))
                    return String(localized: "Account creation with \(displayProvider) still needs verification for \(list). Please verify and try again.")
                }
                return String(localized: "Account creation with \(displayProvider) could not be completed. Please try again.")
            case .sessionNotEstablished(let provider):
                let displayProvider = Self.localizedProviderName(provider)
                return String(localized: "\(displayProvider) sign-in finished, but we couldn't activate your ReaderPod session. Please try again.")
            case .sessionPendingTasks(let provider):
                let displayProvider = Self.localizedProviderName(provider)
                return String(localized: "\(displayProvider) sign-in requires completing an additional account requirement before your session can become active.")
            }
        }
    }

    public enum AccountDeletionError: LocalizedError, Sendable {
        case missingAuthToken
        case serverErasureFailed(statusCode: Int?)
        case tokenRevocationFailed(statusCode: Int?)

        public var errorDescription: String? {
            switch self {
            case .missingAuthToken:
                return String(localized: "Unable to verify your session before deleting your account. Please sign in again.")
            case .serverErasureFailed(let code):
                if let code {
                    return String(localized: "ReaderPod could not confirm that your account was deleted (HTTP \(code)).")
                }
                return String(localized: "ReaderPod could not confirm that your account was deleted.")
            case .tokenRevocationFailed(let code):
                if let code {
                    return String(localized: "Couldn't revoke your personal API tokens (HTTP \(code)). Your account was not deleted — please try again.")
                }
                return String(localized: "Couldn't revoke your personal API tokens. Your account was not deleted — please try again.")
            }
        }
    }

    public static var currentUserID: String? {
        guard isClerkConfigured, !productSigningOut else { return nil }
        return Clerk.shared.user?.id
    }

    public static var currentUserEmail: String? {
        guard isClerkConfigured, !productSigningOut else { return nil }
        return Clerk.shared.user?.primaryEmailAddress?.emailAddress
    }

    // The base is resolved once per build. No URLSession handler exists for the unavailable
    // scheme and ReaderPodProductRequest accepts only HTTPS, so even legacy nonoptional URL
    // callers cannot make a network request or sign a product read when configuration is absent.
    public nonisolated static let apiBaseURL: URL = {
        #if DEBUG
        let isDebug = true
        #else
        let isDebug = false
        #endif
        let raw = Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String
        return productAPIEndpoint(raw, isDebug: isDebug)
    }()

    nonisolated static func productAPIEndpoint(_ raw: String?, isDebug: Bool) -> URL {
        if let configured = configuredEndpoint(raw, isDebug: isDebug) { return configured }
        Logger(subsystem: "app.readerpod.ios", category: "Configuration")
            .error("Product networking is disabled: configure a valid API_BASE_URL for this build.")
        return URL(string: "readerpod-unconfigured:/v1") ?? URL(fileURLWithPath: "/dev/null")
    }

    /// Builds a canonical `/v1/<path>` URL from `apiBaseURL` without duplicating the `/v1` segment.
    nonisolated public static func v1Endpoint(_ path: String) -> URL? {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !trimmed.isEmpty else { return nil }
        let versionedBase = apiBaseURL.pathComponents.contains("v1")
            ? apiBaseURL
            : apiBaseURL.appendingPathComponent("v1")
        return trimmed.split(separator: "/").reduce(versionedBase) { partial, segment in
            partial.appendingPathComponent(String(segment))
        }
    }

    private nonisolated static func configuredEndpoint(_ raw: String?, isDebug: Bool) -> URL? {
        guard let raw, !raw.contains("$("),
              let url = URL(string: raw, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        // #649: these are two verified origins of the same production Worker, not a
        // classification based on whether a hostname happens to contain "preview".
        if isDebug {
            let canonicalHost = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if ["getreaderpod.app", "readerpod-edge-gateway.orvilo-preview.workers.dev"].contains(canonicalHost) {
                return nil
            }
        }
        return url
    }

    struct ProductReadLease: Equatable, Sendable {
        let subject: String
        let session: String
        let generation: UInt64
    }

    private static var productGeneration: UInt64 = 0
    private static var activeSignOutCount = 0
    private static var productSigningOut: Bool { activeSignOutCount > 0 }
    private static var freshInstallSignOutTask: Task<Void, Never>?

    // Pin the SDK-owned user and active session before and after token retrieval.
    // This is the same first-party lease boundary used by the protected native client.
    static var productReadLease: ProductReadLease? {
        guard !productSigningOut, isClerkConfigured, let session = Clerk.shared.session, session.status == .active,
              session.expireAt > Date(), let user = Clerk.shared.user,
              session.user?.id == user.id, !user.id.isEmpty, !session.id.isEmpty else { return nil }
        return .init(subject: user.id, session: session.id, generation: productGeneration)
    }

    nonisolated static func isFirstPartyAPILocation(_ url: URL) -> Bool {
        ReaderPodProductRequest(baseURL: apiBaseURL).isAPILocation(url)
    }

    private static var preparedProductLease: ProductReadLease?
    private static var productSetup: (lease: ProductReadLease, id: UUID, task: Task<Void, Error>)?
    private static var lastSubscriptionCheck: (lease: ProductReadLease, check: SubscriptionCheck)?

    fileprivate static func preparedProductToken() async throws -> String? {
        guard let lease = productReadLease, let token = try await Clerk.shared.auth.getToken(),
              !token.isEmpty, productReadLease == lease, !Task.isCancelled else { return nil }
        if preparedProductLease != lease {
            let task: Task<Void, Error>
            let id: UUID
            if let current = productSetup, current.lease == lease {
                task = current.task
                id = current.id
            } else {
                productSetup?.task.cancel()
                let client = ReaderPodAPIClient(baseURL: apiBaseURL,
                    tokenProvider: StaticAuthTokenProvider(token: token), transport: ReaderPodURLSessions.api)
                id = UUID()
                task = Task { try await client.initializeProductAccount() }
                productSetup = (lease, id, task)
            }
            defer { if productSetup?.id == id { productSetup = nil } }
            try await task.value
            guard productReadLease == lease, !Task.isCancelled else { return nil }
            preparedProductLease = lease
        }
        return token
    }

    static let productHTTP = ResilientHTTPClient(
        configuration: .init(maxRetries: 0),
        transport: ReaderPodURLSessions.api,
        streamingSession: ReaderPodURLSessions.api
    )

    static let extendedFeedProductHTTP = ResilientHTTPClient(
        configuration: .init(defaultTimeout: 32, maxRetries: 0),
        transport: ReaderPodURLSessions.extendedFeed,
        streamingSession: ReaderPodURLSessions.extendedFeed
    )

    static func hasProductAdmission(_ lease: ProductReadLease) -> Bool {
        productReadLease == lease && preparedProductLease == lease
    }

    static func requireProductAdmission() async throws -> ProductReadLease {
        guard let lease = productReadLease else { throw URLError(.userAuthenticationRequired) }
        if !hasProductAdmission(lease) {
            do {
                guard try await preparedProductToken() != nil else { throw URLError(.userAuthenticationRequired) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw URLError(.userAuthenticationRequired)
            }
        }
        guard hasProductAdmission(lease), !Task.isCancelled else { throw URLError(.userAuthenticationRequired) }
        return lease
    }

    static func signedProductRequest(
        _ original: URLRequest, purpose: ReaderPodProductRequest.Purpose, expectedLease: ProductReadLease? = nil
    ) async throws -> (URLRequest, ProductReadLease) {
        let boundary = ReaderPodProductRequest(baseURL: apiBaseURL)
        guard let lease = productReadLease, expectedLease == nil || expectedLease == lease,
              boundary.permits(original, purpose: purpose) else { throw URLError(.userAuthenticationRequired) }
        let token: String?
        do {
            token = try await ClerkAuthTokenProvider().bearerToken()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Only onboarding may distinguish airplane mode, to read already-downloaded items.
            // Token, server, and admission refusals remain closed for every protected request.
            if case .onboarding = purpose, let offline = error as? URLError,
               offline.code == .notConnectedToInternet { throw offline }
            throw URLError(.userAuthenticationRequired)
        }
        guard let token, hasProductAdmission(lease), !Task.isCancelled else { throw URLError(.userAuthenticationRequired) }
        return (try boundary.authorize(original, purpose: purpose, with: token), lease)
    }

    static func dataForProductRead(
        _ original: URLRequest, purpose: ReaderPodProductRequest.Purpose, expectedLease: ProductReadLease? = nil
    ) async throws -> (Data, URLResponse) {
        let (request, lease) = try await signedProductRequest(original, purpose: purpose, expectedLease: expectedLease)
        let httpClient = (purpose == .feed && request.timeoutInterval > 15) ? extendedFeedProductHTTP : productHTTP
        let result = try await httpClient.data(for: request)
        guard hasProductAdmission(lease), result.1.url == request.url, !Task.isCancelled else {
            throw CancellationError()
        }
        if let http = result.1 as? HTTPURLResponse,
           ReaderPodProductRequest.admissionUnavailable(http, data: result.0) {
            if preparedProductLease == lease { preparedProductLease = nil }
            // Onboarding distinguishes an explicit rejection from temporary admission unavailability.
            if case .onboarding = purpose, http.statusCode == 401 { return result }
            throw URLError(.userAuthenticationRequired)
        }
        return result
    }

    public static var isTelemetryEnabled: Bool {
        !UserDefaults.standard.bool(forKey: telemetryOptOutDefaultsKey)
    }

    public static func setTelemetryEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(!enabled, forKey: telemetryOptOutDefaultsKey)
        reliabilityTelemetry.setEnabled(enabled)
        postHogDispatchQueue.async {
            postHogCaptureGate.withLock { $0.enabled = enabled }
        }
        guard isPostHogConfigured else { return }
        postHogDispatchQueue.async {
            if enabled {
                PostHogSDK.shared.optIn()
            } else {
                PostHogSDK.shared.optOut()
            }
        }
    }

    private static func buildTelemetryContext() -> ReliabilityTelemetryContext {
        let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "1.0.0"
        let appBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "1"
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osVersionString = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        let deviceClass: ReliabilityDeviceClass = {
            #if targetEnvironment(simulator)
            return .simulator
            #elseif canImport(UIKit)
            switch UIDevice.current.userInterfaceIdiom {
            case .pad: return .ipad
            case .phone: return .iphone
            case .mac: return .mac
            default: return .unknown
            }
            #else
            return .mac
            #endif
        }()
        let environment: String = switch Bundle.main.object(forInfoDictionaryKey: "READERPOD_ENVIRONMENT") as? String {
        case "production": "release"
        case "staging": "staging"
        case "debug": "debug"
        default: "unknown"
        }
        return ReliabilityTelemetryContext(
            appVersion: appVersion,
            appBuild: appBuild,
            osVersion: osVersionString,
            deviceClass: deviceClass,
            environment: environment
        )
    }

    /// Always request RevenueCat server-signed responses explicitly rather than relying on SDK defaults.
    /// `subscriptionVerification(from:allowingFree:)` requires `.verified` and rejects `.notRequested`.
    static func makeRevenueCatConfiguration(apiKey: String) -> Configuration {
        Configuration.Builder(withAPIKey: apiKey)
            .with(entitlementVerificationMode: .informational)
            .build()
    }

    public static func configureIfNeeded() {
        guard !isConfigured else { return }
        isConfigured = true

        // Reconcile fresh install / uninstall+reinstall BEFORE Clerk hydrates iOS Keychain items.
        // iOS wipes UserDefaults on uninstall while preserving Keychain; ClerkKit's own
        // `reconcileBiometricCredentialsForCurrentInstallation()` only clears biometric entries
        // and leaves `clerkDeviceToken` and `cachedClient` intact unless purged here first.
        let installResetDecision = InstallSessionResetPolicy.evaluate(defaults: .standard)
        let isFreshInstallPurge: Bool
        switch installResetDecision {
        case .preserveSession:
            isFreshInstallPurge = false
        case .preserveSessionAndMarkSentinel:
            InstallSessionResetPolicy.markInstalled(in: .standard)
            isFreshInstallPurge = false
        case .purgeStaleKeychainSession:
            isFreshInstallPurge = true
            let purgeResult = purgeStaleInstallKeychainItems()
            if purgeResult {
                InstallSessionResetPolicy.markInstalled(in: .standard)
            } else {
                InstallSessionResetPolicy.markPurgePending(in: .standard)
            }
        }

        let telemetryEnabled = isTelemetryEnabled
        reliabilityTelemetry.updateContext(buildTelemetryContext())
        reliabilityTelemetry.setEnabled(telemetryEnabled)
        postHogDispatchQueue.async {
            postHogCaptureGate.withLock { $0.enabled = telemetryEnabled }
        }

        if let clerkKey = Bundle.main.object(forInfoDictionaryKey: "CLERK_PUBLISHABLE_KEY") as? String,
           !clerkKey.isEmpty
        {
            Clerk.configure(publishableKey: clerkKey)
            isClerkConfigured = true
        }

        if let rcKey = Bundle.main.object(forInfoDictionaryKey: "REVENUECAT_PUBLIC_API_KEY") as? String,
           !rcKey.isEmpty
        {
            Purchases.configure(with: makeRevenueCatConfiguration(apiKey: rcKey))
        }

        if isFreshInstallPurge {
            let hasResidualClerkSession = isClerkConfigured && (Clerk.shared.user != nil || Clerk.shared.session != nil)
            let hasResidualPurchasesUser = Purchases.isConfigured && !Purchases.shared.isAnonymous
            if hasResidualClerkSession || hasResidualPurchasesUser {
                if hasResidualClerkSession {
                    activeSignOutCount += 1
                    productGeneration &+= 1
                    preparedProductLease = nil
                }
                freshInstallSignOutTask = Task { @MainActor in
                    await performDefensiveFreshInstallSignOut(
                        clearClerk: hasResidualClerkSession,
                        clearPurchases: hasResidualPurchasesUser
                    )
                }
            }
        }

        if let phToken = Bundle.main.object(forInfoDictionaryKey: "POSTHOG_PROJECT_TOKEN") as? String,
           !phToken.isEmpty
        {
            let phHost = (Bundle.main.object(forInfoDictionaryKey: "POSTHOG_HOST") as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "https://us.i.posthog.com"
            let config = PostHogConfig(projectToken: phToken, host: phHost)
            config.errorTrackingConfig.autoCapture = true
            // Explicit controlled-enum telemetry only (Issue #30): disable swizzled UIViewController
            // screen autocapture to prevent raw hosting controller names and MainActor PostHog lock waits.
            config.captureScreenViews = false
            // Session replay stays disabled by default for private reading, newsletters, and Folio (Issue #30).
            #if os(iOS)
            config.sessionReplay = false
            #endif
            config.optOut = !telemetryEnabled
            PostHogSDK.shared.setup(config)
            isPostHogConfigured = true
            postHogDispatchQueue.async {
                postHogCaptureGate.withLock { $0.configured = true }
            }
            _ = PostHogSDK.shared.onFeatureFlags { _ in
                refreshPostHogFeatureFlagCache()
            }
            refreshPostHogFeatureFlagCache()
        }
    }

    @discardableResult
    private static func purgeStaleInstallKeychainItems() -> Bool {
        let result = InstallSessionResetPolicy.purgeKeychainItems(
            bundleIdentifier: Bundle.main.bundleIdentifier
        ) { query in
            SecItemDelete(query)
        }
        for attempt in result.attempts {
            switch attempt.classification {
            case .cleared, .unsupportedInEnvironment:
                break
            case .deferredDeviceLocked:
                logger.warning(
                    "Deferred fresh-install Keychain purge for \(attempt.service, privacy: .public) (dataProtection=\(attempt.isDataProtectionQuery)): device locked"
                )
            case .failed(let code):
                logger.error(
                    "Fresh-install Keychain purge failed for \(attempt.service, privacy: .public) (dataProtection=\(attempt.isDataProtectionQuery)): OSStatus \(code)"
                )
            }
        }
        return result.allCleared
    }

    private static func performDefensiveFreshInstallSignOut(
        clearClerk: Bool,
        clearPurchases: Bool
    ) async {
        defer {
            if clearClerk {
                activeSignOutCount = max(0, activeSignOutCount - 1)
            }
            freshInstallSignOutTask = nil
        }
        if clearClerk && isClerkConfigured {
            try? await Clerk.shared.auth.signOut()
            Clerk.clearAllKeychainItems()
            UserDefaults.standard.removeObject(forKey: accountEmailDefaultsKey)
        }
        if clearPurchases && Purchases.isConfigured && !Purchases.shared.isAnonymous {
            // Reset RevenueCat to an anonymous user without wiping StoreKit 2 entitlements.
            _ = try? await Purchases.shared.logOut()
        }
        if clearClerk {
            if Clerk.shared.user == nil && Clerk.shared.session == nil && purgeStaleInstallKeychainItems() {
                InstallSessionResetPolicy.markInstalled(in: .standard)
            }
            ReaderPodAppStore.current?.reconcileAuthenticationState()
            NotificationCenter.default.post(
                name: Notification.Name("app.readerpod.authDidChange"),
                object: nil
            )
        }
    }

    // MARK: - Feature Flags & Remote Kill-Switches

    private struct PostHogFeatureFlagProvider: FeatureFlagRemoteProvider {
        let cachedValues: [String: FeatureFlagValue]
        let cachedPayloads: [String: Data]

        func rawFlagValue(forKey key: String) -> FeatureFlagValue? {
            cachedValues[key]
        }

        func rawPayloadData(forKey key: String) -> Data? {
            cachedPayloads[key]
        }
    }

    @MainActor
    final class FeatureFlagCache {
        private(set) var snapshot: any FeatureFlagRemoteProvider = PostHogFeatureFlagProvider(cachedValues: [:], cachedPayloads: [:])

        nonisolated init() {}

        nonisolated func refresh(
            read: @escaping @Sendable (String) -> (value: Any?, payload: Any?),
            onLoaded: (@MainActor @Sendable () -> Void)? = nil
        ) {
            // SDK reads can wait on lower-QoS state. Only publish the finished snapshot on MainActor.
            LiveServicesManager.postHogDispatchQueue.async {
                var values: [String: FeatureFlagValue] = [:]
                var payloads: [String: Data] = [:]
                for flag in ReaderPodFeatureFlag.allCases {
                    let key = flag.rawValue
                    let raw = read(key)
                    values[key] = FeatureFlagEvaluator.parseRemoteObject(raw.value)
                    payloads[key] = FeatureFlagEvaluator.serializePayloadObject(raw.payload)
                }
                let next = PostHogFeatureFlagProvider(cachedValues: values, cachedPayloads: payloads)
                Task { @MainActor in
                    self.snapshot = next
                    onLoaded?()
                }
            }
        }
    }

    private nonisolated static func refreshPostHogFeatureFlagCache(onLoaded: (@MainActor @Sendable () -> Void)? = nil) {
        postHogFeatureFlagCache.refresh(read: { key in
            (PostHogSDK.shared.getFeatureFlag(key, sendFeatureFlagEvent: false),
             PostHogSDK.shared.getFeatureFlagResult(key, sendFeatureFlagEvent: false)?.payload)
        }, onLoaded: onLoaded)
    }

    private static func makeFeatureFlagEvaluator() -> FeatureFlagEvaluator {
        FeatureFlagEvaluator(
            provider: isPostHogConfigured ? postHogFeatureFlagCache.snapshot : nil,
            overrides: featureFlagOverrides,
            payloadOverrides: featureFlagPayloadOverrides
        )
    }

    /// Evaluates a remote PostHog feature flag / kill-switch with fail-safe local defaults.
    /// Honors local QA overrides first, then the latest asynchronously refreshed PostHog snapshot,
    /// then `flag.defaultValue` while PostHog is unconfigured/offline or its first snapshot is pending.
    public static func isFeatureEnabled(_ flag: ReaderPodFeatureFlag) -> Bool {
        let enabled = makeFeatureFlagEvaluator().isEnabled(flag)
        if isPostHogConfigured, postHogFeatureFlagCache.snapshot.rawFlagValue(forKey: flag.rawValue) != nil {
            postHogDispatchQueue.async {
                // Preserve PostHog's real usage analytics without synchronously touching its
                // lower-QoS state from MainActor; the SDK dedupes repeated `$feature_flag_called` events.
                _ = PostHogSDK.shared.getFeatureFlag(flag.rawValue, sendFeatureFlagEvent: true)
            }
        }
        return enabled
    }

    /// Decodes a remote PostHog JSON feature-flag payload into a strongly typed config model.
    public static func featureFlagPayload<T: Decodable>(_ type: T.Type, for flag: ReaderPodFeatureFlag) -> T? {
        makeFeatureFlagEvaluator().decodePayload(type, for: flag)
    }

    /// Remote-controlled App Store native review configuration (PostHog JSON payload with safe local defaults).
    public static func inAppReviewRemoteConfig() -> InAppReviewRemoteConfig {
        featureFlagPayload(InAppReviewRemoteConfig.self, for: .inAppReviewPromptEnabled) ?? .default
    }

    /// Remote-controlled promotional discount popup configuration (PostHog JSON payload with safe local defaults).
    public static func promoPopupRemoteConfig() -> PromoPopupRemoteConfig {
        featureFlagPayload(PromoPopupRemoteConfig.self, for: .promoPopupEnabled) ?? .default
    }

    /// Numeric App Store Connect ID resolved from Info.plist (`APP_STORE_ID`) or PostHog remote config payload.
    public static var appStoreID: String? {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "APP_STORE_ID") as? String,
           let clean = InAppReviewRemoteConfig.sanitizedAppStoreID(raw)
        {
            return clean
        }
        return inAppReviewRemoteConfig().appStoreID
    }

    /// Sets or clears a local in-memory override for QA / debug verification.
    public static func setFeatureFlagOverride(_ flag: ReaderPodFeatureFlag, value: Bool?) {
        featureFlagOverrides[flag] = value
    }

    /// Sets or clears a local in-memory JSON payload override for QA / debug verification.
    public static func setFeatureFlagPayloadOverride<T: Encodable>(_ flag: ReaderPodFeatureFlag, payload: T?) {
        if let payload, let data = try? JSONEncoder().encode(payload) {
            featureFlagPayloadOverrides[flag] = data
        } else {
            featureFlagPayloadOverrides.removeValue(forKey: flag)
        }
    }

    /// Triggers an asynchronous PostHog feature flag refresh when PostHog is configured.
    public static func reloadFeatureFlags(onLoaded: (@MainActor @Sendable () -> Void)? = nil) {
        guard isPostHogConfigured else {
            onLoaded?()
            return
        }
        PostHogBackgroundCallbackBridge.reloadFeatureFlags(on: postHogDispatchQueue) {
            refreshPostHogFeatureFlagCache(onLoaded: onLoaded)
        }
    }

    private static let forbiddenLegacyTelemetryKeys: Set<String> = [
        "url", "raw_url", "canonical_url", "feed_url", "image_url", "avatar_url",
        "title", "article_title", "body", "content", "markdown", "html",
        "summary", "excerpt", "quote", "quoted_text", "selection",
        "note", "note_body", "prompt", "folio_prompt",
        "email", "sender", "sender_email", "author", "author_name",
        "token", "authorization", "cookie", "api_key", "password",
        "error", "error_message", "raw_error", "stack", "stack_trace",
        "path", "file_path", "query_string"
    ]

    /// Captures structured privacy-sanitized telemetry into PostHog off MainActor.
    /// Rejects forbidden keys and raw URLs/emails/tokens/stack traces even on legacy call sites.
    public static func track(_ event: String, properties: [String: Any] = [:]) {
        guard isPostHogConfigured, isTelemetryEnabled else { return }
        var sanitized: [String: ReliabilityPropertyValue] = [:]
        sanitized.reserveCapacity(properties.count)
        for (key, value) in properties {
            let lowerKey = key.lowercased()
            if forbiddenLegacyTelemetryKeys.contains(lowerKey) {
                continue
            }
            if let str = value as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if lowerKey == "reason" || lowerKey == "termination_reason" {
                    sanitized[key] = .string(ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(trimmed))
                } else if ReliabilityPrivacySanitizer.isSafeStringValue(trimmed) {
                    sanitized[key] = .string(trimmed)
                }
            } else if let num = value as? Int {
                sanitized[key] = .int(num)
            } else if let dbl = value as? Double, dbl.isFinite {
                sanitized[key] = .double(dbl)
            } else if let flag = value as? Bool {
                sanitized[key] = .bool(flag)
            }
        }
        enqueuePostHogCapture(event: event, properties: sanitized)
    }

    /// Captures privacy-sanitized author feed/profile resolution failures into PostHog without leaking raw error text or PII.
    public static func trackAuthorFeedLoadFailed(
        domain: String,
        author: String,
        reason: String,
        httpStatus: Int? = nil
    ) {
        _ = author
        let safeDomain = AuthorIdentityMatcher.normalizedDomain(from: domain)
        let safeReason = ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(reason)
        var properties: [String: Any] = [
            "domain": ReliabilityPrivacySanitizer.isSafeStringValue(safeDomain) ? safeDomain : "unknown",
            "error_category": safeReason
        ]
        if let httpStatus {
            properties["http_status"] = httpStatus
        }
        track("author_feed_load_failed", properties: properties)
    }

    /// Ensures the backend product account (`POST /v1/users/session/initialize`) has been initialized
    /// for the active Clerk session lease so brand-new accounts do not hit `401 sign_in_required`
    /// on their very first authenticated API call.
    @discardableResult
    public static func ensureProductSessionInitialized() async -> Bool {
        configureIfNeeded()
        guard let lease = productReadLease else {
            return false
        }
        if hasProductAdmission(lease) {
            return true
        }
        do {
            let token = try await preparedProductToken()
            return token != nil && hasProductAdmission(lease)
        } catch {
            logger.warning("Product session initialization failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static func resetProductSessionState() {
        productGeneration &+= 1
        productSetup?.task.cancel()
        productSetup = nil
        preparedProductLease = nil
        lastSubscriptionCheck = nil
    }

    /// Syncs the authenticated Clerk user identity to RevenueCat, PostHog, local UserDefaults,
    /// and initializes the backend product session (`POST /v1/users/session/initialize`).
    public static func syncAuthenticatedIdentity() async {
        await freshInstallSignOutTask?.value
        if let email = currentUserEmail, !email.isEmpty {
            UserDefaults.standard.set(email, forKey: accountEmailDefaultsKey)
        }
        guard let userID = currentUserID, !userID.isEmpty else { return }
        if isPostHogConfigured, isTelemetryEnabled {
            PostHogBackgroundCallbackBridge.identifyAndReloadFeatureFlags(
                userID: userID,
                on: postHogDispatchQueue
            ) {
                refreshPostHogFeatureFlagCache()
            }
        }
        await ensureProductSessionInitialized()
        await syncRevenueCatIdentity(userID: userID)
    }

    private static func displayLabel(for field: SignUp.Field) -> String {
        switch field {
        case .emailAddress: return String(localized: "email address")
        case .phoneNumber: return String(localized: "phone number")
        case .web3Wallet: return String(localized: "wallet")
        case .username: return String(localized: "username")
        case .passkey: return String(localized: "passkey")
        case .password: return String(localized: "password")
        case .authenticatorApp: return String(localized: "authenticator app")
        case .ticket: return String(localized: "invitation ticket")
        case .backupCode: return String(localized: "backup code")
        case .firstName: return String(localized: "first name")
        case .lastName: return String(localized: "last name")
        case .saml: return String(localized: "SSO")
        case .enterpriseSSO: return String(localized: "enterprise SSO")
        case .legalAccepted: return String(localized: "terms acceptance")
        case .customAction: return String(localized: "additional verification")
        case .oauth: return String(localized: "connected account")
        case .unknown(let raw): return raw.replacingOccurrences(of: "_", with: " ")
        }
    }

    private static func activateAndVerifyAuthenticatedSession(
        createdSessionId: String?,
        provider: String
    ) async throws {
        if let sessionId = createdSessionId,
           !sessionId.isEmpty,
           Clerk.shared.session?.id != sessionId || Clerk.shared.user == nil
        {
            try await Clerk.shared.auth.setActive(sessionId: sessionId)
        }
        if Clerk.shared.user == nil {
            _ = try? await Clerk.shared.refreshClient()
            if Clerk.shared.user == nil {
                let candidateSessionId: String?
                if let createdSessionId, !createdSessionId.isEmpty {
                    candidateSessionId = createdSessionId
                } else {
                    candidateSessionId = Clerk.shared.client?.activeSessions.first?.id
                }
                if let candidateSessionId, !candidateSessionId.isEmpty {
                    try await Clerk.shared.auth.setActive(sessionId: candidateSessionId)
                }
            }
        }
        guard let session = Clerk.shared.session else {
            logger.error("Auth completion for \(provider, privacy: .public) finished without an active Clerk session.")
            throw AccountAuthError.sessionNotEstablished(provider: provider)
        }
        if session.status == .pending {
            logger.error("Auth completion for \(provider, privacy: .public) resulted in a pending Clerk session.")
            throw AccountAuthError.sessionPendingTasks(provider: provider)
        }
        guard session.status == .active,
              Clerk.shared.user != nil,
              let user = Clerk.shared.user,
              !user.id.isEmpty,
              !session.id.isEmpty
        else {
            logger.error(
                "Auth completion for \(provider, privacy: .public) finished without an active user (status=\(session.status.rawValue, privacy: .public))."
            )
            throw AccountAuthError.sessionNotEstablished(provider: provider)
        }
    }

    private static func completeSignInResult(_ signIn: SignIn, provider: String) async throws {
        guard signIn.status == .complete else {
            logger.error("\(provider, privacy: .public) sign-in incomplete with status=\(signIn.status.rawValue, privacy: .public).")
            throw AccountAuthError.incompleteSignIn(status: signIn.status.rawValue, provider: provider)
        }
        try await activateAndVerifyAuthenticatedSession(
            createdSessionId: signIn.createdSessionId,
            provider: provider
        )
    }

    private static func completeSignUpResult(_ signUp: SignUp, provider: String) async throws {
        guard signUp.status == .complete else {
            let missing = signUp.missingFields.map(displayLabel(for:))
            let unverified = signUp.unverifiedFields.map(displayLabel(for:))
            let rawMissing = signUp.missingFields.map(\.rawValue).joined(separator: ",")
            let rawUnverified = signUp.unverifiedFields.map(\.rawValue).joined(separator: ",")
            logger.error(
                "\(provider, privacy: .public) sign-up incomplete with status=\(signUp.status.rawValue, privacy: .public), missing=\(rawMissing, privacy: .public), unverified=\(rawUnverified, privacy: .public)."
            )
            throw AccountAuthError.incompleteSignUp(
                status: signUp.status.rawValue,
                missingFields: missing,
                unverifiedFields: unverified,
                provider: provider
            )
        }
        try await activateAndVerifyAuthenticatedSession(
            createdSessionId: signUp.createdSessionId,
            provider: provider
        )
    }

    private static func completeTransferFlowResult(_ result: TransferFlowResult, provider: String) async throws {
        switch result {
        case .signIn(let signIn):
            try await completeSignInResult(signIn, provider: provider)
        case .signUp(let signUp):
            try await completeSignUpResult(signUp, provider: provider)
        }
    }

    /// Starts Clerk Email OTP sign-in (falling back to sign-up only when the account does not exist yet).
    /// When `reauthenticate` is `true`, signs out only the stale Clerk session first (without touching local app data)
    /// so step-up reverification produces a freshly verified session instead of failing with `session_exists`.
    public static func sendEmailCode(to email: String, reauthenticate: Bool = false) async throws -> ClerkEmailFlow {
        configureIfNeeded()
        await freshInstallSignOutTask?.value
        guard isClerkConfigured else {
            throw AccountActionError.notConfigured
        }
        if reauthenticate && Clerk.shared.user != nil {
            resetProductSessionState()
            try? await Clerk.shared.auth.signOut()
        }
        do {
            let signIn = try await Clerk.shared.auth.signInWithEmailCode(emailAddress: email)
            return .signIn(signIn)
        } catch {
            if reauthenticate && isAlreadySignedInError(error) {
                resetProductSessionState()
                try? await Clerk.shared.auth.signOut()
                let signIn = try await Clerk.shared.auth.signInWithEmailCode(emailAddress: email)
                return .signIn(signIn)
            }
            guard isUserNotFoundError(error) else {
                throw error
            }
            let signUp = try await Clerk.shared.auth.signUp(emailAddress: email)
            let sent = try await signUp.sendEmailCode()
            return .signUp(sent)
        }
    }

    public static func startEmailSignIn(email: String, reauthenticate: Bool = false) async throws -> ClerkEmailFlow {
        try await sendEmailCode(to: email, reauthenticate: reauthenticate)
    }

    public static func verifyEmailCode(_ code: String, flow: ClerkEmailFlow) async throws {
        configureIfNeeded()
        guard isClerkConfigured else {
            throw AccountActionError.notConfigured
        }
        switch flow {
        case .signIn(let signIn):
            let verifiedSignIn = try await signIn.verifyCode(code)
            try await completeSignInResult(verifiedSignIn, provider: "Email")
        case .signUp(let signUp):
            let verifiedSignUp = try await signUp.verifyEmailCode(code)
            try await completeSignUpResult(verifiedSignUp, provider: "Email")
        }
        await syncAuthenticatedIdentity()
    }

    /// Returns `true` if sign-in completed, `false` if the user cancelled (no error alert should be shown).
    public static func signInWithGoogle(reauthenticate: Bool = false) async throws -> Bool {
        configureIfNeeded()
        await freshInstallSignOutTask?.value
        guard isClerkConfigured else {
            throw AccountActionError.notConfigured
        }
        if reauthenticate {
            if Clerk.shared.user != nil {
                resetProductSessionState()
                try? await Clerk.shared.auth.signOut()
            }
        } else if Clerk.shared.user != nil, Clerk.shared.session?.status == .active {
            await syncAuthenticatedIdentity()
            return true
        }
        do {
            let result = try await Clerk.shared.auth.signInWithOAuth(provider: .google)
            try await completeTransferFlowResult(result, provider: "Google")
            await syncAuthenticatedIdentity()
            return true
        } catch {
            if isUserCancelledAuthError(error) {
                return false
            }
            if isAlreadySignedInError(error) {
                if reauthenticate {
                    resetProductSessionState()
                    try? await Clerk.shared.auth.signOut()
                    do {
                        let retryResult = try await Clerk.shared.auth.signInWithOAuth(provider: .google)
                        try await completeTransferFlowResult(retryResult, provider: "Google")
                        await syncAuthenticatedIdentity()
                        return true
                    } catch {
                        if isUserCancelledAuthError(error) { return false }
                        throw error
                    }
                }
                try await activateAndVerifyAuthenticatedSession(createdSessionId: nil, provider: "Google")
                await syncAuthenticatedIdentity()
                return true
            }
            throw error
        }
    }

    /// Returns `true` if sign-in completed, `false` if the user cancelled (no error alert should be shown).
    public static func signInWithApple(reauthenticate: Bool = false) async throws -> Bool {
        configureIfNeeded()
        guard isClerkConfigured else {
            throw AccountActionError.notConfigured
        }
        if reauthenticate {
            if Clerk.shared.user != nil {
                resetProductSessionState()
                try? await Clerk.shared.auth.signOut()
            }
        } else if Clerk.shared.user != nil, Clerk.shared.session?.status == .active {
            await syncAuthenticatedIdentity()
            return true
        }
        do {
            let result = try await Clerk.shared.auth.signInWithApple()
            try await completeTransferFlowResult(result, provider: "Apple")
            await syncAuthenticatedIdentity()
            return true
        } catch {
            if isUserCancelledAuthError(error) {
                return false
            }
            if isAlreadySignedInError(error) {
                if reauthenticate {
                    resetProductSessionState()
                    try? await Clerk.shared.auth.signOut()
                    do {
                        let retryResult = try await Clerk.shared.auth.signInWithApple()
                        try await completeTransferFlowResult(retryResult, provider: "Apple")
                        await syncAuthenticatedIdentity()
                        return true
                    } catch {
                        if isUserCancelledAuthError(error) { return false }
                        throw error
                    }
                }
                try await activateAndVerifyAuthenticatedSession(createdSessionId: nil, provider: "Apple")
                await syncAuthenticatedIdentity()
                return true
            }
            throw error
        }
    }

    private static func isAlreadySignedInError(_ error: Error) -> Bool {
        if error is AccountAuthError || error is AccountActionError {
            return false
        }
        let combined = "\(String(describing: error)) \(error.localizedDescription)".lowercased()
        return combined.contains("already signed in") || combined.contains("session_exists")
    }

    public static func isUserCancelledAuthError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let authError = error as? ASAuthorizationError, authError.code == .canceled {
            return true
        }
        if let webAuthError = error as? ASWebAuthenticationSessionError, webAuthError.code == .canceledLogin {
            return true
        }
        return false
    }

    typealias SubscriptionVerification = AccountSubscriptionStatus<ProductReadLease>.Verification
    typealias SubscriptionCheck = AccountSubscriptionStatus<ProductReadLease>.Check

    static func hasSubscriptionIdentity(_ lease: ProductReadLease) -> Bool {
        !Task.isCancelled && productReadLease == lease && Purchases.isConfigured
            && Purchases.shared.appUserID == lease.subject
    }

    static var usesRevenueCatTestStore: Bool {
        #if DEBUG
        Bundle.main.bundleIdentifier == "app.readerpod.ios.dev"
            && (Bundle.main.object(forInfoDictionaryKey: "REVENUECAT_PUBLIC_API_KEY") as? String)?
                .hasPrefix("test_") == true
        #else
        false
        #endif
    }

    static func subscriptionOffering(from offerings: Offerings) -> Offering? {
        #if DEBUG
        if usesRevenueCatTestStore {
            return offerings.offering(identifier: ReaderPodSubscriptionCatalog.devTestStoreOfferingID)
        }
        #endif
        return offerings.current
    }

    static var hasUnresolvedStoreKitReceiptForCurrentAccount: Bool {
        guard let lease = productReadLease,
              let recorded = lastSubscriptionCheck,
              recorded.lease == lease,
              case .unresolvedReceipt = recorded.check else {
            return false
        }
        return true
    }

    /// Single source of truth for why checkout stays paused after a fresh status refresh,
    /// shared by every purchase surface so none of them can fall back to a silent dead button.
    enum CheckoutBlock: Equatable, Sendable {
        case signInRequired
        case existingStoreKitSubscription
        case unverified

        var title: String {
            switch self {
            case .signInRequired: return String(localized: "Sign In Required")
            case .existingStoreKitSubscription: return String(localized: "Existing Subscription Found")
            case .unverified: return String(localized: "Couldn’t Verify Subscription")
            }
        }

        var message: String {
            switch self {
            case .signInRequired:
                return String(localized: "Sign in to your ReaderPod account before subscribing so your plan stays with your account.")
            case .existingStoreKitSubscription:
                return String(localized: "This Apple Account already has a ReaderPod subscription. Restore it to link it to this account instead of being charged again.")
            case .unverified:
                return String(localized: "We couldn’t confirm your current plan with the App Store, so checkout is paused to prevent double billing. Check your connection and try again.")
            }
        }
    }

    static var currentCheckoutBlock: CheckoutBlock {
        guard productReadLease != nil else { return .signInRequired }
        return hasUnresolvedStoreKitReceiptForCurrentAccount ? .existingStoreKitSubscription : .unverified
    }

    static var offerCodeSignInRequiredMessage: String {
        String(localized: "Sign in to your ReaderPod account before redeeming an offer code.")
    }

    @discardableResult
    private static func recordSubscriptionCheck(
        _ check: SubscriptionCheck, for lease: ProductReadLease
    ) -> SubscriptionCheck {
        if productReadLease == lease {
            lastSubscriptionCheck = (lease, check)
        }
        return check
    }

    /// Only RevenueCat's server-verified current-store answer can authorize the signed-in account.
    /// The SDK's shorter `active` property deliberately includes purchases from *both* environments.
    static func subscriptionVerification(
        from info: CustomerInfo, allowingFree: Bool, testStore: Bool? = nil
    ) -> SubscriptionVerification? {
        guard info.entitlements.verification == .verified else { return nil }
        var entitlements = info.entitlements.activeInCurrentEnvironment
        var tier = ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: Set(entitlements.keys))
        var entitlementID = tier.rawValue

        #if DEBUG
        if testStore ?? usesRevenueCatTestStore {
            // Test Store has no Apple receipt; require RevenueCat's verified sandbox Test Store transactions instead.
            // Ignore unrelated Test Store entitlements so `allowingFree` returns `.free` instead of trapping in `.unavailable`.
            entitlements = info.entitlements.activeInAnyEnvironment.filter {
                $0.value.store == .testStore && $0.value.isSandbox
                    && ($0.key == ReaderPodSubscriptionCatalog.devProEntitlementID
                        || $0.key == ReaderPodSubscriptionCatalog.devPlusEntitlementID)
            }
            if entitlements[ReaderPodSubscriptionCatalog.devProEntitlementID] != nil {
                tier = .pro
                entitlementID = ReaderPodSubscriptionCatalog.devProEntitlementID
            } else if entitlements[ReaderPodSubscriptionCatalog.devPlusEntitlementID] != nil {
                tier = .plus
                entitlementID = ReaderPodSubscriptionCatalog.devPlusEntitlementID
            } else {
                tier = .free
                entitlementID = ""
            }
        }
        #endif
        guard tier.isPaid else {
            guard allowingFree, entitlements.isEmpty else { return nil }
            return SubscriptionVerification(tier: .free, checkedAt: info.requestDate)
        }

        // Pro products can unlock both "pro" and "plus". By preference use the entitlement for
        // the winning tier, never the period/date of the first unrelated dictionary entry.
        guard let entitlement = entitlements[entitlementID] else { return nil }
        return SubscriptionVerification(
            tier: tier, checkedAt: info.requestDate, expiresAt: entitlement.expirationDate,
            willRenew: entitlement.willRenew, isIntroductoryTrial: entitlement.periodType == .trial
        )
    }

    static func matchesStoreEnvironment(_ environment: AppStore.Environment, isSandbox: Bool) -> Bool {
        isSandbox ? (environment == .sandbox || environment == .xcode) : environment == .production
    }

    static func cachedPaidSubscription(for lease: ProductReadLease) -> SubscriptionVerification? {
        guard hasSubscriptionIdentity(lease), let info = Purchases.shared.cachedCustomerInfo,
              hasSubscriptionIdentity(lease) else { return nil }
        return subscriptionVerification(from: info, allowingFree: false)
    }

    static func checkSubscriptionStatus(for lease: ProductReadLease) async -> SubscriptionCheck {
        guard hasSubscriptionIdentity(lease) else {
            return recordSubscriptionCheck(.unavailable, for: lease)
        }
        do {
            let info = try await Purchases.shared.customerInfo(fetchPolicy: .fetchCurrent)
            guard hasSubscriptionIdentity(lease),
                  let result = subscriptionVerification(from: info, allowingFree: true) else {
                return recordSubscriptionCheck(.unavailable, for: lease)
            }
            if result.tier.isPaid || usesRevenueCatTestStore {
                return recordSubscriptionCheck(.verified(result), for: lease)
            }

            // Do not move a receipt from one ReaderPod account to another just to display a plan.
            // A known receipt without an RC entitlement is unresolved until the customer restores it.
            for await verification in Transaction.currentEntitlements {
                switch verification {
                case .verified(let transaction)
                    where matchesStoreEnvironment(transaction.environment, isSandbox: Purchases.shared.isSandbox)
                    && ReaderPodSubscriptionCatalog.allKnownProductIDs.contains(transaction.productID)
                    && transaction.revocationDate == nil:
                    return recordSubscriptionCheck(
                        AccountSubscriptionStatus<ProductReadLease>.confirmed(
                            result, unresolvedStoreKitSubscription: true
                        ),
                        for: lease
                    )
                case .unverified(let transaction, _)
                    where matchesStoreEnvironment(transaction.environment, isSandbox: Purchases.shared.isSandbox)
                    && ReaderPodSubscriptionCatalog.allKnownProductIDs.contains(transaction.productID):
                    return recordSubscriptionCheck(
                        AccountSubscriptionStatus<ProductReadLease>.confirmed(
                            result, unresolvedStoreKitSubscription: true
                        ),
                        for: lease
                    )
                default:
                    continue
                }
            }
            guard hasSubscriptionIdentity(lease) else {
                return recordSubscriptionCheck(.unavailable, for: lease)
            }
            return recordSubscriptionCheck(
                AccountSubscriptionStatus<ProductReadLease>.confirmed(
                    result, unresolvedStoreKitSubscription: false
                ),
                for: lease
            )
        } catch {
            return recordSubscriptionCheck(.unavailable, for: lease)
        }
    }

    /// The legacy system sheet reports dismissal, not whether a code was redeemed.
    /// Purchases observes new transactions and publishes CustomerInfo updates itself, including
    /// ones that arrive after the sheet closes. Never restore the device receipt here.
    static func refreshSubscriptionTierAfterOfferCodeRedemption(
        for lease: ProductReadLease, since openedAt: Date
    ) async -> SubscriptionTier? {
        guard hasSubscriptionIdentity(lease) else { return nil }
        for await result in Transaction.currentEntitlements {
            guard hasSubscriptionIdentity(lease) else { return nil }
            guard case .verified(let transaction) = result,
                  matchesStoreEnvironment(transaction.environment, isSandbox: Purchases.shared.isSandbox),
                  ReaderPodSubscriptionCatalog.allKnownProductIDs.contains(transaction.productID),
                  transaction.revocationDate == nil, transaction.offer?.type == .code,
                  transaction.purchaseDate >= openedAt else { continue }

            // A device transaction only identifies the redemption. It cannot grant this account access.
            guard let info = try? await Purchases.shared.customerInfo(fetchPolicy: .fetchCurrent),
                  hasSubscriptionIdentity(lease),
                  let verified = subscriptionVerification(from: info, allowingFree: false),
                  info.entitlements.activeInCurrentEnvironment.values.contains(where: {
                      $0.productIdentifier == transaction.productID
                  }) else { return nil }
            recordSubscriptionCheck(.verified(verified), for: lease)
            ReaderPodAppStore.current?.applySubscriptionCheck(.verified(verified), for: lease)
            return verified.tier
        }
        return nil
    }

    public static func signOut() async {
        activeSignOutCount += 1
        productGeneration &+= 1
        defer { activeSignOutCount = max(0, activeSignOutCount - 1) }
        productSetup?.task.cancel()
        productSetup = nil
        preparedProductLease = nil
        lastSubscriptionCheck = nil
        configureIfNeeded()
        await freshInstallSignOutTask?.value
        if isClerkConfigured {
            try? await Clerk.shared.auth.signOut()
        }
        if Purchases.isConfigured {
            _ = try? await Purchases.shared.logOut()
        }
        postHogDispatchQueue.async {
            PostHogSDK.shared.reset()
        }
        reliabilityTelemetry.reset()
        UserDefaults.standard.removeObject(forKey: accountEmailDefaultsKey)
    }

    private struct AccountErasureRequestPayload: Encodable, Sendable {
        let confirmation_phrase: String
        let recent_auth_token: String
    }

    private struct PersonalAPITokenSummary: Decodable, Sendable {
        let id: String
    }

    private struct PersonalAPITokenListEnvelope: Decodable, Sendable {
        let tokens: [PersonalAPITokenSummary]?
    }

    struct ErasureConfirmation: Decodable {
        struct Receipt: Decodable {
            let clerk_deleted: Bool
        }

        let status: String
        let receipt: Receipt

        static func confirmsDeletion(_ data: Data) -> Bool {
            guard let response = try? JSONDecoder().decode(Self.self, from: data) else { return false }
            return response.status == "completed" && response.receipt.clerk_deleted
        }
    }

    /// The profile screen signs out and clears local data after this server confirmation.
    public static func deleteCurrentAccount() async throws -> String {
        configureIfNeeded()
        await freshInstallSignOutTask?.value
        guard isClerkConfigured, let user = Clerk.shared.user else {
            throw AccountActionError.notSignedIn
        }
        let accountID = user.id
        let rawToken = try await Clerk.shared.auth.getToken()
        let bearerToken = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !bearerToken.isEmpty, currentUserID == accountID else {
            throw AccountDeletionError.missingAuthToken
        }
        // The backend erases Clerk. Revoke the user's API tokens while their JWT still works.
        try await revokeEdgePersonalAPITokens(bearerToken: bearerToken)
        try await requestBackendAccountErasure(bearerToken: bearerToken)
        return accountID
    }

    private static func requestBackendAccountErasure(bearerToken: String) async throws {
        guard let endpoint = v1Endpoint("sync/account/erasure-requests") else {
            throw AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        let payload = AccountErasureRequestPayload(
            confirmation_phrase: "DELETE MY ACCOUNT",
            recent_auth_token: bearerToken
        )
        let body = try JSONEncoder().encode(payload)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await ResilientHTTPClient.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        if (200...299).contains(http.statusCode) {
            guard ErasureConfirmation.confirmsDeletion(data) else {
                throw AccountDeletionError.serverErasureFailed(statusCode: http.statusCode)
            }
            return
        }
        logger.error("Account erasure endpoint \(endpoint.path, privacy: .public) returned HTTP \(http.statusCode)")
        if http.statusCode == 401 || http.statusCode == 403 {
            throw AccountActionError.notSignedIn
        }
        throw AccountDeletionError.serverErasureFailed(statusCode: http.statusCode)
    }

    private static func revokeEdgePersonalAPITokens(bearerToken: String) async throws {
        guard let listEndpoint = v1Endpoint("integrations/tokens") else {
            throw AccountDeletionError.tokenRevocationFailed(statusCode: nil)
        }
        var listRequest = URLRequest(url: listEndpoint)
        listRequest.httpMethod = "GET"
        listRequest.timeoutInterval = 12
        listRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        listRequest.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await ResilientHTTPClient.shared.data(for: listRequest)
        guard let http = response as? HTTPURLResponse else {
            throw AccountDeletionError.tokenRevocationFailed(statusCode: nil)
        }
        if http.statusCode == 404 {
            return
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw AccountActionError.notSignedIn
        }
        guard (200...299).contains(http.statusCode) else {
            logger.error("Failed to list personal API tokens during account deletion: HTTP \(http.statusCode)")
            throw AccountDeletionError.tokenRevocationFailed(statusCode: http.statusCode)
        }
        let tokens: [PersonalAPITokenSummary]
        if let envelope = try? JSONDecoder().decode(PersonalAPITokenListEnvelope.self, from: data),
           let wrapped = envelope.tokens {
            tokens = wrapped
        } else if let direct = try? JSONDecoder().decode([PersonalAPITokenSummary].self, from: data) {
            tokens = direct
        } else {
            tokens = []
        }
        guard !tokens.isEmpty else { return }

        for token in tokens {
            let encodedID = token.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? token.id
            let revokeEndpoint = listEndpoint.appendingPathComponent(encodedID)
            var revokeRequest = URLRequest(url: revokeEndpoint)
            revokeRequest.httpMethod = "DELETE"
            revokeRequest.timeoutInterval = 10
            revokeRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            revokeRequest.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

            let (_, revokeResponse) = try await ResilientHTTPClient.shared.data(for: revokeRequest)
            guard let revokeHTTP = revokeResponse as? HTTPURLResponse else {
                throw AccountDeletionError.tokenRevocationFailed(statusCode: nil)
            }
            if (200...299).contains(revokeHTTP.statusCode) || revokeHTTP.statusCode == 404 {
                continue
            }
            if revokeHTTP.statusCode == 401 || revokeHTTP.statusCode == 403 {
                throw AccountActionError.notSignedIn
            }
            logger.error("Failed to revoke personal API token \(token.id, privacy: .public): HTTP \(revokeHTTP.statusCode)")
            throw AccountDeletionError.tokenRevocationFailed(statusCode: revokeHTTP.statusCode)
        }
    }

    public static func requestEmailChange(to newEmail: String) async throws -> EmailAddress {
        configureIfNeeded()
        guard isClerkConfigured, let user = Clerk.shared.user else {
            throw AccountActionError.notSignedIn
        }
        let trimmed = newEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = user.emailAddresses.first(where: {
            $0.emailAddress.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return try await existing.sendCode()
        }
        let created = try await user.createEmailAddress(trimmed)
        return try await created.sendCode()
    }

    public static func verifyEmailChange(code: String, emailAddress: EmailAddress) async throws {
        configureIfNeeded()
        guard isClerkConfigured else {
            throw AccountActionError.notConfigured
        }
        _ = try await emailAddress.verifyCode(code)
        if let user = Clerk.shared.user {
            _ = try await user.update(.init(primaryEmailAddressId: emailAddress.id))
        }
        await syncAuthenticatedIdentity()
    }

    // MARK: - RevenueCat Plus & Pro Entitlements

    /// Ensures RevenueCat is identified with the active Clerk user ID before purchasing or restoring,
    /// preventing anonymous-ID purchases when a user signed in immediately before opening the paywall.
    public static func syncRevenueCatIdentity(userID: String) async {
        let trimmed = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard productReadLease?.subject == trimmed, Purchases.isConfigured else { return }
        guard Purchases.shared.appUserID != trimmed else { return }
        do {
            _ = try await Purchases.shared.logIn(trimmed)
        } catch {
            let nsError = error as NSError
            purchasesLogger.warning(
                "RevenueCat identity sync failed before purchase (domain=\(nsError.domain, privacy: .public), code=\(nsError.code))"
            )
        }
    }

    /// Canonical single-source-of-truth purchase entrypoint for all paywall and promotional offer surfaces.
    /// Ensures Clerk -> RevenueCat identity parity before checkout, handles user cancellation and pending
    /// approvals cleanly, transparently recovers already-purchased subscriptions, and emits structured diagnostics.
    public static func purchasePackage(
        _ package: Package,
        strategy: StoreKitPromoPurchaseStrategy = .packageOnly
    ) async throws -> PurchaseFlowOutcome {
        configureIfNeeded()
        guard Purchases.isConfigured else { throw PurchaseConfigurationError.notConfigured }
        guard let lease = productReadLease,
              let store = ReaderPodAppStore.current, store.canCheckOutSubscription else {
            throw PurchaseConfigurationError.subscriptionUnverified
        }
        guard hasSubscriptionIdentity(lease) else { throw PurchaseConfigurationError.subscriptionUnverified }
        let requestedTier = ReaderPodSubscriptionCatalog.tier(forProductID: package.storeProduct.productIdentifier)
        if requestedTier.isPaid && requestedTier == store.paidSubscriptionTier {
            return .activated(requestedTier)
        }

        let productID = package.storeProduct.productIdentifier
        do {
            let result: PurchaseResultData
            switch strategy {
            case .winBack(let winBackOffer):
                let params = PurchaseParams.Builder(package: package)
                    .with(winBackOffer: winBackOffer)
                    .build()
                result = try await Purchases.shared.purchase(params)
            case .promotional(let promoOffer):
                result = try await Purchases.shared.purchase(package: package, promotionalOffer: promoOffer)
            case .packageOnly:
                result = try await Purchases.shared.purchase(package: package)
            }

            guard hasSubscriptionIdentity(lease) else { throw CancellationError() }
            if result.userCancelled {
                return .cancelled
            }

            if let verified = subscriptionVerification(from: result.customerInfo, allowingFree: false) {
                recordSubscriptionCheck(.verified(verified), for: lease)
                store.applySubscriptionCheck(.verified(verified), for: lease)
                return .activated(verified.tier)
            }

            // Handle rare TestFlight / StoreKit 2 sync lag before reporting pending approval.
            if let verified = await checkSubscriptionStatus(for: lease).verification, verified.tier.isPaid {
                store.applySubscriptionCheck(.verified(verified), for: lease)
                return .activated(verified.tier)
            }
            guard hasSubscriptionIdentity(lease) else { throw CancellationError() }

            return .pendingApproval
        } catch {
            if !hasSubscriptionIdentity(lease) || isPurchaseCancelledError(error) {
                return .cancelled
            }
            if isPaymentPendingError(error) {
                return .pendingApproval
            }
            if isProductAlreadyPurchasedError(error) {
                if let verified = await checkSubscriptionStatus(for: lease).verification, verified.tier.isPaid {
                    store.applySubscriptionCheck(.verified(verified), for: lease)
                    return .activated(verified.tier)
                }
                guard hasSubscriptionIdentity(lease) else { return .cancelled }
            }

            recordPurchaseFailureDiagnostics(error, productID: productID, isRestore: false)
            throw error
        }
    }

    private nonisolated static func errorChain(from error: Error) -> [Error] {
        var chain: [Error] = []
        var current: Error? = error
        var depth = 0
        while let err = current, depth < 5 {
            chain.append(err)
            let nsError = err as NSError
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
            depth += 1
        }
        return chain
    }

    private nonisolated static func directRevenueCatErrorCode(from error: Error) -> RevenueCat.ErrorCode? {
        if let rcError = error as? RevenueCat.ErrorCode {
            return rcError
        }
        let nsError = error as NSError
        if let bridged = nsError.asErrorCode {
            return bridged
        }
        if nsError.domain == RevenueCat.ErrorCode.errorDomain
            || nsError.domain == "RCPurchasesErrorCodeDomain"
            || nsError.domain == "RevenueCat.ErrorCode"
        {
            return RevenueCat.ErrorCode(rawValue: nsError.code)
        }
        return nil
    }

    private nonisolated static func revenueCatErrorCode(from error: Error) -> RevenueCat.ErrorCode? {
        for err in errorChain(from: error) {
            if let code = directRevenueCatErrorCode(from: err) {
                return code
            }
        }
        return nil
    }

    public nonisolated static func isPurchaseCancelledError(_ error: Error) -> Bool {
        for err in errorChain(from: error) {
            if err is CancellationError {
                return true
            }
            if let rcCode = directRevenueCatErrorCode(from: err), rcCode == .purchaseCancelledError {
                return true
            }
            if let storeKitError = err as? StoreKitError, case .userCancelled = storeKitError {
                return true
            }
            if let skError = err as? SKError, skError.code == .paymentCancelled {
                return true
            }
            let nsError = err as NSError
            if nsError.domain == SKErrorDomain, nsError.code == SKError.paymentCancelled.rawValue {
                return true
            }
        }
        return false
    }

    public nonisolated static func isPaymentPendingError(_ error: Error) -> Bool {
        revenueCatErrorCode(from: error) == .paymentPendingError
    }

    public nonisolated static func isProductAlreadyPurchasedError(_ error: Error) -> Bool {
        revenueCatErrorCode(from: error) == .productAlreadyPurchasedError
    }

    /// Maps StoreKit 2, SKError, URLError, and subscription SDK errors into accurate, vendor-free
    /// alert copy with compact diagnostic codes for real-device support and TestFlight triage.
    public nonisolated static func classifyPurchaseError(
        _ error: Error,
        isRestore: Bool = false
    ) -> PurchaseErrorPresentation {
        if isPurchaseCancelledError(error) {
            return PurchaseErrorPresentation(
                shouldShowAlert: false,
                isRetryable: false,
                title: "",
                message: "",
                diagnosticCode: "RC-1"
            )
        }

        if let configError = error as? PurchaseConfigurationError {
            switch configError {
            case .notConfigured:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Subscriptions Unavailable"),
                    message: String(localized: "App Store subscriptions aren’t configured in this build yet. (Code: CFG-1)"),
                    diagnosticCode: "CFG-1"
                )
            case .subscriptionUnverified:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Subscription Status Unavailable"),
                    message: configError.localizedDescription,
                    diagnosticCode: "CFG-4"
                )
            case .packageUnavailable:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Plan Unavailable"),
                    message: String(localized: "The selected subscription plan isn’t currently available. Please try again later. (Code: CFG-3)"),
                    diagnosticCode: "CFG-3"
                )
            }
        }

        if let proError = error as? ProPurchaseError {
            switch proError {
            case .notConfigured:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Subscriptions Unavailable"),
                    message: String(localized: "App Store subscriptions aren’t configured in this build yet. (Code: CFG-1)"),
                    diagnosticCode: "CFG-1"
                )
            case .noOfferingAvailable:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: true,
                    title: String(localized: "Store Unavailable"),
                    message: String(localized: "Subscription plans aren’t available from the App Store right now. Please try again in a moment. (Code: CFG-2)"),
                    diagnosticCode: "CFG-2"
                )
            case .packageUnavailable:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Plan Unavailable"),
                    message: String(localized: "The selected subscription plan isn’t currently available. Please try again later. (Code: CFG-3)"),
                    diagnosticCode: "CFG-3"
                )
            }
        }

        if let rcCode = revenueCatErrorCode(from: error) {
            let diagnosticCode = "RC-\(rcCode.rawValue)"
            switch rcCode {
            case .purchaseCancelledError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: false,
                    isRetryable: false,
                    title: "",
                    message: "",
                    diagnosticCode: diagnosticCode
                )

            case .paymentPendingError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Purchase Pending"),
                    message: String(localized: "Your App Store purchase is awaiting approval or confirmation."),
                    diagnosticCode: diagnosticCode
                )

            case .purchaseNotAllowedError, .insufficientPermissionsError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Purchases Unavailable"),
                    message: String(localized: "In-app purchases aren’t allowed on this device. Check Screen Time or App Store settings."),
                    diagnosticCode: diagnosticCode
                )

            case .receiptAlreadyInUseError, .receiptInUseByOtherSubscriberError, .purchaseBelongsToOtherUser:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Already Linked to Another Account"),
                    message: String(localized: "This App Store subscription is already linked to another ReaderPod account. Sign in to that account or tap Restore Purchases."),
                    diagnosticCode: diagnosticCode
                )

            case .productAlreadyPurchasedError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Already Subscribed"),
                    message: String(localized: "This App Store subscription is already active on your Apple Account. Tap Restore Purchases to sync it to this device. (Code: \(diagnosticCode))"),
                    diagnosticCode: diagnosticCode
                )

            case .networkError, .offlineConnectionError, .productRequestTimedOut:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: true,
                    title: String(localized: "Connection Problem"),
                    message: isRestore
                        ? String(localized: "Couldn’t reach the App Store to restore your purchases. Check your internet connection and try again.")
                        : String(localized: "Couldn’t reach the App Store. Check your internet connection and try again."),
                    diagnosticCode: diagnosticCode
                )

            case .invalidCredentialsError,
                 .configurationError,
                 .invalidReceiptError,
                 .missingReceiptFileError,
                 .invalidAppleSubscriptionKeyError,
                 .unexpectedBackendResponseError,
                 .unknownBackendError,
                 .signatureVerificationFailed,
                 .apiEndpointBlockedError,
                 .customerInfoError,
                 .systemInfoError,
                 .invalidAppUserIdError,
                 .unsupportedError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: true,
                    title: String(localized: "App Store Verification Failed"),
                    message: isRestore
                        ? String(localized: "App Store purchase verification failed while restoring your subscription. Please try again or contact support if this continues. (Code: \(diagnosticCode))")
                        : String(localized: "App Store purchase verification failed. Please try again or contact support if this continues. (Code: \(diagnosticCode))"),
                    diagnosticCode: diagnosticCode
                )

            case .storeProblemError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: true,
                    title: String(localized: "Store Unavailable"),
                    message: isRestore
                        ? String(localized: "The App Store couldn’t process your restore request right now. Please try again in a moment. (Code: \(diagnosticCode))")
                        : String(localized: "The App Store couldn’t process your purchase right now. Please try again in a moment. (Code: \(diagnosticCode))"),
                    diagnosticCode: diagnosticCode
                )

            case .productNotAvailableForPurchaseError, .purchaseInvalidError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Store Unavailable"),
                    message: String(localized: "This subscription plan isn’t currently available in your App Store storefront. Please try again later or contact support. (Code: \(diagnosticCode))"),
                    diagnosticCode: diagnosticCode
                )

            case .operationAlreadyInProgressForProductError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Purchase In Progress"),
                    message: String(localized: "An App Store purchase for this plan is already in progress. Wait a moment and check your subscription status. (Code: \(diagnosticCode))"),
                    diagnosticCode: diagnosticCode
                )

            case .ineligibleError, .invalidPromotionalOfferError:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: false,
                    title: String(localized: "Offer Unavailable"),
                    message: String(localized: "This App Store offer isn’t currently eligible for your account. (Code: \(diagnosticCode))"),
                    diagnosticCode: diagnosticCode
                )

            default:
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: true,
                    title: isRestore ? String(localized: "Restore Failed") : String(localized: "App Store Verification Failed"),
                    message: isRestore
                        ? String(localized: "Couldn’t verify your App Store purchases right now. Please try again or contact support if this continues. (Code: \(diagnosticCode))")
                        : String(localized: "App Store purchase verification couldn’t be completed right now. Please try again or contact support if this continues. (Code: \(diagnosticCode))"),
                    diagnosticCode: diagnosticCode
                )
            }
        }

        for err in errorChain(from: error) {
            if let storeKitError = err as? StoreKitError {
                switch storeKitError {
                case .userCancelled:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: false,
                        isRetryable: false,
                        title: "",
                        message: "",
                        diagnosticCode: "SK2-CANCEL"
                    )
                case .networkError(let urlError):
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: true,
                        title: String(localized: "Connection Problem"),
                        message: isRestore
                            ? String(localized: "Couldn’t reach the App Store to restore your purchases. Check your internet connection and try again.")
                            : String(localized: "Couldn’t reach the App Store. Check your internet connection and try again."),
                        diagnosticCode: "URL-\(urlError.errorCode)"
                    )
                case .notAvailableInStorefront:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: false,
                        title: String(localized: "Store Unavailable"),
                        message: String(localized: "This subscription plan isn’t currently available in your App Store storefront. (Code: SK2-STOREFRONT)"),
                        diagnosticCode: "SK2-STOREFRONT"
                    )
                case .notEntitled:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: false,
                        title: String(localized: "App Store Verification Failed"),
                        message: String(localized: "App Store purchase verification couldn’t confirm an active subscription for this account. (Code: SK2-ENTITLEMENT)"),
                        diagnosticCode: "SK2-ENTITLEMENT"
                    )
                default:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: true,
                        title: String(localized: "Store Unavailable"),
                        message: isRestore
                            ? String(localized: "The App Store couldn’t process your restore request right now. Please try again in a moment. (Code: SK2-STORE)")
                            : String(localized: "The App Store couldn’t process your purchase right now. Please try again in a moment. (Code: SK2-STORE)"),
                        diagnosticCode: "SK2-STORE"
                    )
                }
            }

            if let purchaseError = err as? Product.PurchaseError {
                switch purchaseError {
                case .purchaseNotAllowed:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: false,
                        title: String(localized: "Purchases Unavailable"),
                        message: String(localized: "In-app purchases aren’t allowed on this device. Check Screen Time or App Store settings."),
                        diagnosticCode: "SK2-NOT-ALLOWED"
                    )
                case .productUnavailable:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: false,
                        title: String(localized: "Store Unavailable"),
                        message: String(localized: "This subscription plan isn’t currently available in your App Store storefront. (Code: SK2-UNAVAILABLE)"),
                        diagnosticCode: "SK2-UNAVAILABLE"
                    )
                case .ineligibleForOffer,
                     .invalidOfferIdentifier,
                     .invalidOfferPrice,
                     .invalidOfferSignature,
                     .missingOfferParameters:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: false,
                        title: String(localized: "Offer Unavailable"),
                        message: String(localized: "This App Store offer couldn’t be verified right now. (Code: SK2-OFFER)"),
                        diagnosticCode: "SK2-OFFER"
                    )
                default:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: true,
                        title: String(localized: "Store Unavailable"),
                        message: String(localized: "The App Store couldn’t process your purchase right now. Please try again in a moment. (Code: SK2-PURCHASE)"),
                        diagnosticCode: "SK2-PURCHASE"
                    )
                }
            }

            if let skError = err as? SKError {
                let diagnosticCode = "SK-\(skError.code.rawValue)"
                switch skError.code {
                case .paymentCancelled:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: false,
                        isRetryable: false,
                        title: "",
                        message: "",
                        diagnosticCode: diagnosticCode
                    )
                case .clientInvalid, .paymentNotAllowed:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: false,
                        title: String(localized: "Purchases Unavailable"),
                        message: String(localized: "In-app purchases aren’t allowed on this device. Check Screen Time or App Store settings."),
                        diagnosticCode: diagnosticCode
                    )
                case .storeProductNotAvailable:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: false,
                        title: String(localized: "Store Unavailable"),
                        message: String(localized: "This subscription plan isn’t currently available in your App Store storefront. (Code: \(diagnosticCode))"),
                        diagnosticCode: diagnosticCode
                    )
                case .cloudServiceNetworkConnectionFailed:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: true,
                        title: String(localized: "Connection Problem"),
                        message: isRestore
                            ? String(localized: "Couldn’t reach the App Store to restore your purchases. Check your internet connection and try again.")
                            : String(localized: "Couldn’t reach the App Store. Check your internet connection and try again."),
                        diagnosticCode: diagnosticCode
                    )
                default:
                    return PurchaseErrorPresentation(
                        shouldShowAlert: true,
                        isRetryable: true,
                        title: String(localized: "Store Unavailable"),
                        message: isRestore
                            ? String(localized: "The App Store couldn’t process your restore request right now. Please try again in a moment. (Code: \(diagnosticCode))")
                            : String(localized: "The App Store couldn’t process your purchase right now. Please try again in a moment. (Code: \(diagnosticCode))"),
                        diagnosticCode: diagnosticCode
                    )
                }
            }

            if let urlError = err as? URLError {
                return PurchaseErrorPresentation(
                    shouldShowAlert: true,
                    isRetryable: true,
                    title: String(localized: "Connection Problem"),
                    message: isRestore
                        ? String(localized: "Couldn’t reach the App Store to restore your purchases. Check your internet connection and try again.")
                        : String(localized: "Couldn’t reach the App Store. Check your internet connection and try again."),
                    diagnosticCode: "URL-\(urlError.errorCode)"
                )
            }
        }

        let nsError = error as NSError
        let fallbackCode = "ERR-\(nsError.code)"
        return PurchaseErrorPresentation(
            shouldShowAlert: true,
            isRetryable: true,
            title: isRestore ? String(localized: "Restore Failed") : String(localized: "App Store Verification Failed"),
            message: isRestore
                ? String(localized: "Couldn’t restore your App Store purchases right now. Please try again or contact support if this continues. (Code: \(fallbackCode))")
                : String(localized: "App Store purchase verification couldn’t be completed right now. Please try again or contact support if this continues. (Code: \(fallbackCode))"),
            diagnosticCode: fallbackCode
        )
    }

    private static func recordPurchaseFailureDiagnostics(
        _ error: Error,
        productID: String,
        isRestore: Bool
    ) {
        let nsError = error as NSError
        let rcCode = revenueCatErrorCode(from: error)
        let presentation = classifyPurchaseError(error, isRestore: isRestore)
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        let rcCodeValue = rcCode.map { "RC-\($0.rawValue)" } ?? "none"
        let readableCode = (nsError.userInfo["readable_error_code"] as? String)
            ?? (nsError.userInfo["rc_code_name"] as? String)
            ?? "none"

        purchasesLogger.error(
            """
            Purchase flow failed (isRestore=\(isRestore, privacy: .public), productID=\(productID, privacy: .public), \
            diagnosticCode=\(presentation.diagnosticCode, privacy: .public), rcErrorCode=\(rcCodeValue, privacy: .public), \
            readableCode=\(readableCode, privacy: .public), domain=\(nsError.domain, privacy: .public), \
            code=\(nsError.code, privacy: .public), underlyingDomain=\(underlying?.domain ?? "none", privacy: .public), \
            underlyingCode=\(underlying?.code ?? -1, privacy: .public), description=\(nsError.localizedDescription, privacy: .public))
            """
        )

        var properties: [String: Any] = [
            "rc_error_code": rcCodeValue,
            "error_domain": nsError.domain,
            "error_code": nsError.code,
            "diagnostic_code": presentation.diagnosticCode,
            "product_id": productID,
            "is_restore": isRestore
        ]
        if let underlying {
            properties["underlying_domain"] = underlying.domain
            properties["underlying_code"] = underlying.code
        }
        track("purchase_failed", properties: properties)
    }

    static func observeSubscriptionTierUpdates(
        for lease: ProductReadLease,
        onPaid: @escaping @MainActor (SubscriptionVerification) -> Void,
        onPaidEntitlementDisappeared: @escaping @MainActor () async -> Void
    ) async {
        guard hasSubscriptionIdentity(lease) else { return }
        var hadPaid = cachedPaidSubscription(for: lease) != nil
        for await _ in Purchases.shared.customerInfoStream {
            guard hasSubscriptionIdentity(lease) else { return }
            // Ignore replayed events; the SDK cache is keyed to the current RC identity.
            if let current = cachedPaidSubscription(for: lease) {
                hadPaid = true
                onPaid(current)
            } else if hadPaid {
                // Recheck only the paid-to-absent edge. Cached absence never confirms Free.
                hadPaid = false
                await onPaidEntitlementDisappeared()
            }
        }
    }

    public static func restoreSubscriptionTier() async throws -> SubscriptionTier {
        configureIfNeeded()
        guard Purchases.isConfigured else { throw PurchaseConfigurationError.notConfigured }
        guard let lease = productReadLease else { throw PurchaseConfigurationError.subscriptionUnverified }
        await syncRevenueCatIdentity(userID: lease.subject)
        guard hasSubscriptionIdentity(lease) else { throw PurchaseConfigurationError.subscriptionUnverified }
        do {
            let info = try await Purchases.shared.restorePurchases()
            guard hasSubscriptionIdentity(lease) else { throw CancellationError() }
            if let verified = subscriptionVerification(from: info, allowingFree: false) {
                recordSubscriptionCheck(.verified(verified), for: lease)
                ReaderPodAppStore.current?.applySubscriptionCheck(.verified(verified), for: lease)
                return verified.tier
            }
            let result = await checkSubscriptionStatus(for: lease)
            guard hasSubscriptionIdentity(lease) else { throw CancellationError() }
            ReaderPodAppStore.current?.applySubscriptionCheck(result, for: lease)
            guard let verified = result.verification else { throw PurchaseConfigurationError.subscriptionUnverified }
            return verified.tier
        } catch {
            if !isPurchaseCancelledError(error) {
                recordPurchaseFailureDiagnostics(error, productID: "restore", isRestore: true)
            }
            throw error
        }
    }

    private static func isUserNotFoundError(_ error: Error) -> Bool {
        if error is URLError {
            return false
        }
        let combined = "\(String(describing: error)) \(error.localizedDescription)".lowercased()
        let notFoundIndicators = [
            "form_identifier_not_found",
            "identifier_not_found",
            "couldn't find your account",
            "account not found",
            "user not found"
        ]
        return notFoundIndicators.contains { combined.contains($0) }
    }
}

public enum PurchaseFlowOutcome: Sendable, Equatable {
    case activated(SubscriptionTier)
    case pendingApproval
    case cancelled
}

public struct PurchaseErrorPresentation: Sendable, Equatable {
    public let shouldShowAlert: Bool
    public let isRetryable: Bool
    public let title: String
    public let message: String
    public let diagnosticCode: String

    public init(
        shouldShowAlert: Bool,
        isRetryable: Bool,
        title: String,
        message: String,
        diagnosticCode: String
    ) {
        self.shouldShowAlert = shouldShowAlert
        self.isRetryable = isRetryable
        self.title = title
        self.message = message
        self.diagnosticCode = diagnosticCode
    }
}

public enum ClerkEmailFlow: Sendable {
    case signIn(SignIn)
    case signUp(SignUp)
}

/// Bridges ClerkKit 1.8.0 active session JWTs to `ReaderPodAPIClient` Bearer Authorization.
public struct ClerkAuthTokenProvider: AuthTokenProvider, Sendable {
    public init() {}

    public func bearerToken() async throws -> String? {
        try await LiveServicesManager.preparedProductToken()
    }
}

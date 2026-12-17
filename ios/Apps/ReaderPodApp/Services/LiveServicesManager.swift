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

private final class AccountErasureNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct PostHogReliabilityTelemetrySink: ReliabilityTelemetrySink {
    func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
        LiveServicesManager.enqueuePostHogCapture(event: event, properties: properties)
    }
}

/// Configures live Clerk, RevenueCat, and PostHog SDKs from Info.plist keys (zero hardcoded secrets in Swift).
@MainActor
public enum LiveServicesManager {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveServicesManager")
    private static var isConfigured = false
    private static var isClerkConfigured = false
    private static var isPostHogConfigured = false
    private static var featureFlagOverrides: [ReaderPodFeatureFlag: Bool] = [:]
    private static var cachedPostHogFeatureFlags: [String: FeatureFlagValue] = [:]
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

    public enum ProPurchaseError: LocalizedError {
        case notConfigured
        case noOfferingAvailable
        case packageUnavailable

        public var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "Subscriptions are not configured in this build yet."
            case .noOfferingAvailable:
                return "Subscription plans are currently unavailable. Please try again later."
            case .packageUnavailable:
                return "The selected subscription plan is not currently available."
            }
        }
    }

    public enum AccountActionError: LocalizedError {
        case notConfigured
        case notSignedIn

        public var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "Authentication is not configured in this build yet."
            case .notSignedIn:
                return "You must be signed in to manage this account."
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
                return "Unable to verify your session before deleting your account. Please sign in again."
            case .serverErasureFailed(let code):
                if let code {
                    return "ReaderPod has not confirmed deletion (HTTP \(code)). You can check the status again."
                }
                return "ReaderPod has not confirmed deletion. You can check the status again."
            case .tokenRevocationFailed(let code):
                if let code {
                    return "Couldn't revoke your personal API tokens (HTTP \(code)). Your account was not deleted — please try again."
                }
                return "Couldn't revoke your personal API tokens. Your account was not deleted — please try again."
            }
        }
    }

    public static var currentUserID: String? {
        guard isClerkConfigured else { return nil }
        return Clerk.shared.user?.id
    }

    public static var currentUserEmail: String? {
        guard isClerkConfigured else { return nil }
        return Clerk.shared.user?.primaryEmailAddress?.emailAddress
    }

    public nonisolated static var apiBaseURL: URL {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String,
           !raw.isEmpty,
           let url = URL(string: raw)
        {
            return url
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "readerpod-edge-gateway.orvilo-preview.workers.dev"
        components.path = "/v1"
        return components.url ?? URL(fileURLWithPath: "/")
    }

    struct ProductReadLease: Equatable, Sendable {
        let subject: String
        let session: String
        let generation: UInt64
    }

    private static var productGeneration: UInt64 = 0
    private static var productSigningOut = false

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
            // An initialization/identity refusal is not a product transport error.
            throw URLError(.userAuthenticationRequired)
        }
        guard let token, hasProductAdmission(lease), !Task.isCancelled else { throw URLError(.userAuthenticationRequired) }
        return (try boundary.authorize(original, purpose: purpose, with: token), lease)
    }

    static func dataForProductRead(
        _ original: URLRequest, purpose: ReaderPodProductRequest.Purpose, expectedLease: ProductReadLease? = nil
    ) async throws -> (Data, URLResponse) {
        let (request, lease) = try await signedProductRequest(original, purpose: purpose, expectedLease: expectedLease)
        let result = try await productHTTP.data(for: request)
        guard hasProductAdmission(lease), result.1.url == request.url, !Task.isCancelled else {
            throw CancellationError()
        }
        if let http = result.1 as? HTTPURLResponse,
           ReaderPodProductRequest.admissionUnavailable(http, data: result.0) {
            if preparedProductLease == lease { preparedProductLease = nil }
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
        let environment: String = {
            #if DEBUG
            return "debug"
            #else
            return apiBaseURL.host?.contains("preview") == true ? "staging" : "release"
            #endif
        }()
        return ReliabilityTelemetryContext(
            appVersion: appVersion,
            appBuild: appBuild,
            osVersion: osVersionString,
            deviceClass: deviceClass,
            environment: environment
        )
    }

    public static func configureIfNeeded() {
        guard !isConfigured else { return }
        isConfigured = true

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
            Purchases.configure(withAPIKey: rcKey)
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

    // MARK: - Feature Flags & Remote Kill-Switches

    private struct PostHogFeatureFlagProvider: FeatureFlagRemoteProvider {
        let cachedValues: [String: FeatureFlagValue]

        func rawFlagValue(forKey key: String) -> FeatureFlagValue? {
            cachedValues[key]
        }
    }

    /// Refreshes the MainActor feature-flag snapshot on PostHog's serial `.default` queue.
    /// `PostHogSDK.shared.getFeatureFlag` must never be called synchronously from `@MainActor`:
    /// it can wait on PostHog's lower-QoS internal state and trip Thread Performance Checker.
    private nonisolated static func refreshPostHogFeatureFlagCache() {
        postHogDispatchQueue.async {
            var resolved: [String: FeatureFlagValue] = [:]
            for flag in ReaderPodFeatureFlag.allCases {
                if let value = FeatureFlagEvaluator.parseRemoteObject(PostHogSDK.shared.getFeatureFlag(flag.rawValue, sendFeatureFlagEvent: false)) {
                    resolved[flag.rawValue] = value
                }
            }
            Task { @MainActor in
                cachedPostHogFeatureFlags = resolved
            }
        }
    }

    /// Evaluates a remote PostHog feature flag / kill-switch with fail-safe local defaults.
    /// Honors local QA overrides first, then the latest asynchronously refreshed PostHog snapshot,
    /// then `flag.defaultValue` while PostHog is unconfigured/offline or its first snapshot is pending.
    public static func isFeatureEnabled(_ flag: ReaderPodFeatureFlag) -> Bool {
        let provider: (any FeatureFlagRemoteProvider)? = isPostHogConfigured
            ? PostHogFeatureFlagProvider(cachedValues: cachedPostHogFeatureFlags)
            : nil
        let evaluator = FeatureFlagEvaluator(
            provider: provider,
            overrides: featureFlagOverrides
        )
        let enabled = evaluator.isEnabled(flag)
        if isPostHogConfigured, cachedPostHogFeatureFlags[flag.rawValue] != nil {
            postHogDispatchQueue.async {
                // Preserve PostHog's real usage analytics without synchronously touching its
                // lower-QoS state from MainActor; the SDK dedupes repeated `$feature_flag_called` events.
                _ = PostHogSDK.shared.getFeatureFlag(flag.rawValue, sendFeatureFlagEvent: true)
            }
        }
        return enabled
    }

    /// Sets or clears a local in-memory override for QA / debug verification.
    public static func setFeatureFlagOverride(_ flag: ReaderPodFeatureFlag, value: Bool?) {
        featureFlagOverrides[flag] = value
    }

    /// Triggers an asynchronous PostHog feature flag refresh when PostHog is configured.
    public static func reloadFeatureFlags() {
        guard isPostHogConfigured else { return }
        postHogDispatchQueue.async {
            PostHogSDK.shared.reloadFeatureFlags {
                refreshPostHogFeatureFlagCache()
            }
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

    /// Syncs the authenticated Clerk user identity to RevenueCat, PostHog, and local UserDefaults.
    public static func syncAuthenticatedIdentity() async {
        if let email = currentUserEmail, !email.isEmpty {
            UserDefaults.standard.set(email, forKey: accountEmailDefaultsKey)
        }
        guard let userID = currentUserID, !userID.isEmpty else { return }
        if isPostHogConfigured, isTelemetryEnabled {
            postHogDispatchQueue.async {
                PostHogSDK.shared.identify(userID)
            }
        }
        if Purchases.isConfigured {
            _ = try? await Purchases.shared.logIn(userID)
        }
    }

    /// Starts Clerk Email OTP sign-in (falling back to sign-up only when the account does not exist yet).
    /// When `reauthenticate` is `true`, signs out only the stale Clerk session first (without touching local app data)
    /// so step-up reverification produces a freshly verified session instead of failing with `session_exists`.
    public static func sendEmailCode(to email: String, reauthenticate: Bool = false) async throws -> ClerkEmailFlow {
        configureIfNeeded()
        guard isClerkConfigured else {
            throw AccountActionError.notConfigured
        }
        if reauthenticate && Clerk.shared.user != nil {
            try? await Clerk.shared.auth.signOut()
        }
        do {
            let signIn = try await Clerk.shared.auth.signInWithEmailCode(emailAddress: email)
            return .signIn(signIn)
        } catch {
            if reauthenticate && isAlreadySignedInError(error) {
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
            _ = try await signIn.verifyCode(code)
        case .signUp(let signUp):
            _ = try await signUp.verifyEmailCode(code)
        }
        await syncAuthenticatedIdentity()
    }

    /// Returns `true` if sign-in completed, `false` if the user cancelled (no error alert should be shown).
    public static func signInWithGoogle(reauthenticate: Bool = false) async throws -> Bool {
        configureIfNeeded()
        if reauthenticate {
            if isClerkConfigured && Clerk.shared.user != nil {
                try? await Clerk.shared.auth.signOut()
            }
        } else if Clerk.shared.user != nil {
            await syncAuthenticatedIdentity()
            return true
        }
        do {
            _ = try await Clerk.shared.auth.signInWithOAuth(provider: .google)
            await syncAuthenticatedIdentity()
            return true
        } catch {
            if isUserCancelledAuthError(error) {
                return false
            }
            if isAlreadySignedInError(error) {
                if reauthenticate {
                    try? await Clerk.shared.auth.signOut()
                    do {
                        _ = try await Clerk.shared.auth.signInWithOAuth(provider: .google)
                        await syncAuthenticatedIdentity()
                        return true
                    } catch {
                        if isUserCancelledAuthError(error) { return false }
                        throw error
                    }
                }
                await syncAuthenticatedIdentity()
                return true
            }
            throw error
        }
    }

    /// Returns `true` if sign-in completed, `false` if the user cancelled (no error alert should be shown).
    public static func signInWithApple(reauthenticate: Bool = false) async throws -> Bool {
        configureIfNeeded()
        if reauthenticate {
            if isClerkConfigured && Clerk.shared.user != nil {
                try? await Clerk.shared.auth.signOut()
            }
        } else if Clerk.shared.user != nil {
            await syncAuthenticatedIdentity()
            return true
        }
        do {
            _ = try await Clerk.shared.auth.signInWithApple()
            await syncAuthenticatedIdentity()
            return true
        } catch {
            if isUserCancelledAuthError(error) {
                return false
            }
            if isAlreadySignedInError(error) {
                if reauthenticate {
                    try? await Clerk.shared.auth.signOut()
                    do {
                        _ = try await Clerk.shared.auth.signInWithApple()
                        await syncAuthenticatedIdentity()
                        return true
                    } catch {
                        if isUserCancelledAuthError(error) { return false }
                        throw error
                    }
                }
                await syncAuthenticatedIdentity()
                return true
            }
            throw error
        }
    }

    private static func isAlreadySignedInError(_ error: Error) -> Bool {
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

    /// Checks RevenueCat Pro entitlement and repairs reinstall anonymous-ID drift via StoreKit 2 `Transaction.currentEntitlements` + `syncPurchases()`.
    public static func refreshProEntitlementWithReinstallRepair() async -> Bool {
        configureIfNeeded()
        guard Purchases.isConfigured else { return false }
        let knownProductIDs: Set<String> = [
            "app.readerpod.pro.annual",
            "app.readerpod.pro.monthly"
        ]
        do {
            let info = try await Purchases.shared.customerInfo()
            if !info.entitlements.active.isEmpty {
                return true
            }
            // Reinstall safeguard: if StoreKit 2 already holds a verified active entitlement for our products,
            // silently sync purchases with RevenueCat without prompting a StoreKit login sheet.
            var hasVerifiedStoreKitEntitlement = false
            for await result in Transaction.currentEntitlements {
                if case .verified(let transaction) = result,
                   knownProductIDs.contains(transaction.productID),
                   transaction.revocationDate == nil {
                    hasVerifiedStoreKitEntitlement = true
                    break
                }
            }
            if hasVerifiedStoreKitEntitlement {
                let synced = try await Purchases.shared.syncPurchases()
                return !synced.entitlements.active.isEmpty
            }
            return false
        } catch {
            return false
        }
    }

    public static func signOut() async {
        productSigningOut = true
        productGeneration &+= 1
        defer { productSigningOut = false }
        productSetup?.task.cancel()
        productSetup = nil
        preparedProductLease = nil
        configureIfNeeded()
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

    public struct AccountDeletionOutcome: Sendable, Equatable {
        public let receiptID: String?
        public let clerkDeleted: Bool
        public let signedInWithApple: Bool
        public let appleTokenRevoked: Bool
        public let appleManualRevocationRequired: Bool
        let receiptRequestID: UUID?

        public static let appleRevocationInstructions =
            "Your ReaderPod account and server data have been deleted. To finish disconnecting Sign in with Apple, open Settings → Apple Account → Sign in with Apple → ReaderPod → Stop Using Apple ID."

        public init(
            receiptID: String?,
            clerkDeleted: Bool,
            signedInWithApple: Bool,
            appleTokenRevoked: Bool,
            appleManualRevocationRequired: Bool,
            receiptRequestID: UUID? = nil
        ) {
            self.receiptID = receiptID
            self.clerkDeleted = clerkDeleted
            self.signedInWithApple = signedInWithApple
            self.appleTokenRevoked = appleTokenRevoked
            self.appleManualRevocationRequired = appleManualRevocationRequired
            self.receiptRequestID = receiptRequestID
        }
    }

    private struct PendingErasure: Codable {
        let subject: String
        let requestID: UUID
        let secret: String
        let usesAppleSignIn: Bool
        let createdAt: Date
    }

    private struct ErasureRequestBody: Encodable {
        let confirmation_phrase = "DELETE MY ACCOUNT"
        let receipt_request_id: UUID
        let receipt_access_secret: String
    }

    private static var erasureTicketKey: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.readerpod.account-erasure-receipt",
         kSecAttrAccount as String: apiBaseURL.absoluteString]
    }

    private static func loadErasureTicket() throws -> PendingErasure? {
        var query = erasureTicketKey
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else {
            throw AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        let pending = try JSONDecoder().decode(PendingErasure.self, from: data)
        if Date().timeIntervalSince(pending.createdAt) >= 7 * 24 * 60 * 60 {
            SecItemDelete(erasureTicketKey as CFDictionary)
            return nil
        }
        return pending
    }

    private static func storeErasureTicket(subject: String, usesAppleSignIn: Bool) throws -> PendingErasure {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { storage in
            guard let base = storage.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, storage.count, base)
        }
        guard status == errSecSuccess else { throw AccountDeletionError.serverErasureFailed(statusCode: nil) }
        let pending = PendingErasure(
            subject: subject, requestID: UUID(),
            secret: bytes.map { String(format: "%02x", $0) }.joined(),
            usesAppleSignIn: usesAppleSignIn, createdAt: Date()
        )
        var item = erasureTicketKey
        item[kSecValueData as String] = try JSONEncoder().encode(pending)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        return pending
    }

    static var canCheckPendingAccountDeletion: Bool {
        guard let pending = try? loadErasureTicket() else { return false }
        return currentUserID == nil || currentUserID == pending.subject
    }

    static func acknowledgeDeletionReceipt(_ outcome: AccountDeletionOutcome) {
        guard let pending = try? loadErasureTicket(),
              pending.requestID == outcome.receiptRequestID else { return }
        SecItemDelete(erasureTicketKey as CFDictionary)
    }

    private static var erasureURL: URL {
        let base = apiBaseURL.path.contains("/v1") ? apiBaseURL : apiBaseURL.appendingPathComponent("v1")
        return base.appendingPathComponent("sync").appendingPathComponent("account")
            .appendingPathComponent("erasure-requests")
    }

    private static func exchangeErasureRequest(_ request: URLRequest) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: AccountErasureNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let url = request.url, isFirstPartyAPILocation(url) else {
            throw AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == url else {
            throw AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        return (data, http.statusCode)
    }

    private static func lookUpErasure(_ pending: PendingErasure) async throws -> VerifiedAccountErasureReceipt? {
        var request = URLRequest(url: erasureURL.appendingPathComponent(pending.requestID.uuidString.lowercased()))
        request.timeoutInterval = 12
        request.setValue("ErasureReceipt \(pending.secret)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, code) = try await exchangeErasureRequest(request)
        if code == 404 { return nil }
        return try VerifiedAccountErasureReceipt.decodeAndValidate(
            from: data, statusCode: code, expectedRequestID: pending.requestID
        )
    }

    private static func outcome(
        _ receipt: VerifiedAccountErasureReceipt, pending: PendingErasure
    ) -> AccountDeletionOutcome {
        AccountDeletionOutcome(
            receiptID: receipt.receiptID, clerkDeleted: receipt.clerkDeleted,
            signedInWithApple: pending.usesAppleSignIn, appleTokenRevoked: receipt.appleTokenRevoked,
            appleManualRevocationRequired: pending.usesAppleSignIn && !receipt.appleTokenRevoked,
            receiptRequestID: pending.requestID
        )
    }

    static func checkPendingAccountDeletion() async throws -> AccountDeletionOutcome {
        guard let pending = try loadErasureTicket(), currentUserID == nil || currentUserID == pending.subject else {
            throw AccountActionError.notSignedIn
        }
        guard let receipt = try await lookUpErasure(pending) else {
            throw AccountDeletionError.serverErasureFailed(statusCode: 404)
        }
        guard currentUserID == nil || currentUserID == pending.subject else {
            throw AccountActionError.notSignedIn
        }
        return outcome(receipt, pending: pending)
    }

    @discardableResult
    public static func deleteCurrentAccount() async throws -> AccountDeletionOutcome {
        configureIfNeeded()
        guard let lease = productReadLease, let user = Clerk.shared.user, user.id == lease.subject else {
            throw AccountActionError.notSignedIn
        }
        let saved = try loadErasureTicket()
        if let saved, saved.subject != lease.subject { throw AccountActionError.notSignedIn }
        let existing = user.verifiedExternalAccounts.isEmpty ? user.externalAccounts : user.verifiedExternalAccounts
        let pending = try saved ?? storeErasureTicket(
            subject: lease.subject, usesAppleSignIn: existing.contains { $0.provider.lowercased().contains("apple") }
        )
        let receipt: VerifiedAccountErasureReceipt
        if saved != nil, let recovered = try await lookUpErasure(pending) {
            receipt = recovered
        } else {
            guard let bearer = try await Clerk.shared.auth.getToken(), !bearer.isEmpty,
                  productReadLease == lease, !Task.isCancelled else {
                throw AccountDeletionError.missingAuthToken
            }
            var request = URLRequest(url: erasureURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.httpBody = try JSONEncoder().encode(ErasureRequestBody(
                receipt_request_id: pending.requestID, receipt_access_secret: pending.secret
            ))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            do {
                let (data, code) = try await exchangeErasureRequest(request)
                receipt = try VerifiedAccountErasureReceipt.decodeAndValidate(
                    from: data, statusCode: code, expectedRequestID: pending.requestID
                )
            } catch {
                // A lost response is not success; allow only the bound durable receipt to resolve it.
                guard !Task.isCancelled, let recovered = try? await lookUpErasure(pending) else { throw error }
                receipt = recovered
            }
        }
        guard currentUserID == nil || currentUserID == lease.subject else { throw AccountActionError.notSignedIn }
        try? await Clerk.shared.auth.signOut()
        if Purchases.isConfigured { _ = try? await Purchases.shared.logOut() }
        postHogDispatchQueue.async { PostHogSDK.shared.reset() }
        reliabilityTelemetry.reset()
        UserDefaults.standard.removeObject(forKey: accountEmailDefaultsKey)
        return outcome(receipt, pending: pending)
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

    // MARK: - RevenueCat Pro Entitlements

    public static func observeProEntitlementUpdates(
        _ onUpdate: @escaping @MainActor (Bool) -> Void
    ) async {
        #if canImport(RevenueCat)
        guard Purchases.isConfigured else { return }
        for await info in Purchases.shared.customerInfoStream {
            if Task.isCancelled { break }
            onUpdate(!info.entitlements.active.isEmpty)
        }
        #endif
    }

    public static func refreshProEntitlement() async -> Bool {
        guard Purchases.isConfigured else { return false }
        do {
            let info = try await Purchases.shared.customerInfo()
            return !info.entitlements.active.isEmpty
        } catch {
            return false
        }
    }

    public static func purchasePro(isAnnual: Bool) async throws -> Bool {
        guard Purchases.isConfigured else {
            throw ProPurchaseError.notConfigured
        }
        let offerings = try await Purchases.shared.offerings()
        guard let currentOffering = offerings.current else {
            throw ProPurchaseError.noOfferingAvailable
        }
        let targetPackage: Package? = isAnnual
            ? (currentOffering.annual ?? currentOffering.availablePackages.first(where: { $0.packageType == .annual }))
            : (currentOffering.monthly ?? currentOffering.availablePackages.first(where: { $0.packageType == .monthly }))
        guard let package = targetPackage else {
            throw ProPurchaseError.packageUnavailable
        }
        let result = try await Purchases.shared.purchase(package: package)
        if result.userCancelled {
            return false
        }
        return !result.customerInfo.entitlements.active.isEmpty
    }

    public static func restoreProPurchases() async throws -> Bool {
        guard Purchases.isConfigured else {
            throw ProPurchaseError.notConfigured
        }
        let info = try await Purchases.shared.restorePurchases()
        return !info.entitlements.active.isEmpty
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

func isValidEmailAddress(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
    let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty else { return false }
    let domain = parts[1]
    guard let dotIndex = domain.lastIndex(of: "."),
          dotIndex > domain.startIndex,
          domain.distance(from: domain.index(after: dotIndex), to: domain.endIndex) >= 2 else {
        return false
    }
    return true
}

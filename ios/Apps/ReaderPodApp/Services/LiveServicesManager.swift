import AuthenticationServices
import ClerkKit
import Foundation
import os
import PostHog
import ReaderPodCore
import RevenueCat
import StoreKit
#if canImport(UIKit)
import UIKit
#endif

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

    /// Thread-safe gate + serial `.default`-QoS queue so `PostHogSDK.shared.capture` NEVER runs
    /// synchronously on `@MainActor` (User-interactive QoS) and cannot trigger QoS priority inversions
    /// against PostHog's internal `.default`-QoS storage/flush queues.
    private nonisolated static let postHogCaptureGate = OSAllocatedUnfairLock<(configured: Bool, enabled: Bool)>(
        initialState: (false, false)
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
            isEnabled: false,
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
        case approvalPending

        public var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "Your subscription status couldn't be verified. Sign in and try again."
            case .noOfferingAvailable:
                return "Subscription plans are currently unavailable. Please try again later."
            case .approvalPending:
                return "Follow Apple’s instructions to complete or approve this purchase."
            case .packageUnavailable:
                return "The selected subscription plan is not currently available."
            }
        }
    }

    public enum AccountActionError: LocalizedError {
        case notConfigured
        case notSignedIn
        case googleSignInIncomplete

        public var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "Authentication is not configured in this build yet."
            case .notSignedIn:
                return "You must be signed in to manage this account."
            case .googleSignInIncomplete:
                return "Google sign-in didn’t finish. Please try again."
            }
        }
    }

    public enum AccountDeletionError: LocalizedError, Sendable {
        case missingAuthToken
        case erasureDidNotStart
        case serverErasureFailed(statusCode: Int?)

        public var errorDescription: String? {
            switch self {
            case .missingAuthToken:
                return "Sign in again to verify this account before requesting deletion."
            case .erasureDidNotStart:
                return "Account deletion is currently unavailable. Your request did not start."
            case .serverErasureFailed:
                return "ReaderPod couldn’t confirm the status of your request. Check again in Account."
            }
        }
    }

    /// An active SDK-owned account, not a remembered user profile or a guest.
    /// Every protected request still independently requires server verification.
    struct ProductAccount: Hashable, Sendable {
        let subject: String
        let session: String
        let epoch: UInt64
    }

    private static let rejectedProductSessionsKey = "readerpod.authentication.rejectedScopedSessions.v1"
    private static var rejectedFixtureSessionKey: String?

    private static var presentedProductAccount: ProductAccount? {
        guard !AppleSessionBoundary.shared.locked else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if !isClerkConfigured, let fixture = ReaderPodLoopbackSession.active {
            return .init(subject: fixture.subject, session: "isolated-loopback", epoch: identityGeneration)
        }
        #endif
        guard let verified = verifiedSession, let subject = Clerk.shared.user?.id else { return nil }
        return .init(subject: subject, session: verified.session, epoch: identityGeneration)
    }

    static var productAccount: ProductAccount? {
        guard let displayed = presentedProductAccount, !isRejectedProductAccount(displayed) else { return nil }
        return displayed
    }

    static var needsProductReauthentication: Bool {
        presentedProductAccount.map(isRejectedProductAccount) == true
    }

    nonisolated static let productAuthorizationRejected = Notification.Name("app.readerpod.productAuthorizationRejected")

    /// A hash of an issuer-local session is a visibility fence, not a
    /// signed grant, user identifier, or credential for retries or Share.
    private static func rejectedProductSessionKey(_ account: ProductAccount) -> String {
        LocatorBuilder.sha256Hex("readerpod-rejected-session-v1\n" + apiBaseURL.absoluteString + "\n" +
            account.subject + "\n" + account.session)
    }

    private static func isRejectedProductAccount(_ account: ProductAccount) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        if !isClerkConfigured, ReaderPodLoopbackSession.active != nil {
            return rejectedFixtureSessionKey == rejectedProductSessionKey(account)
        }
        #endif
        let key = rejectedProductSessionKey(account)
        let values = UserDefaults.standard.dictionary(forKey: rejectedProductSessionsKey) ?? [:]
        guard let expires = values[key] as? Double else { return false }
        return expires > Date().timeIntervalSince1970
    }

    nonisolated static func isAuthoritativeProductRejection(_ data: Data, response: HTTPURLResponse) -> Bool {
        response.statusCode == 401 && response.mimeType == "application/json" &&
            DiscoverPresentation.isPrivateNoStore(response) &&
            response.value(forHTTPHeaderField: "WWW-Authenticate")?.trimmingCharacters(in: .whitespaces).lowercased() == "bearer" &&
            response.value(forHTTPHeaderField: "Vary")?.trimmingCharacters(in: .whitespaces).lowercased() == "authorization" &&
            data.elementsEqual(#"{"code":"sign_in_required"}"#.utf8)
    }

    @discardableResult
    static func fenceRejectedProductRequest(
        _ account: ProductAccount, request: URLRequest, data: Data, response: HTTPURLResponse
    ) -> Bool {
        guard !Task.isCancelled, account == productAccount,
              let url = request.url, response.url == url, firstPartyAPIPath(url) != nil,
              request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true,
              isAuthoritativeProductRejection(data, response: response),
              suppressProductSession(account)
        else { return false }
        NotificationCenter.default.post(name: productAuthorizationRejected, object: nil)
        return true
    }

    /// Used for an authoritative rejection or an explicit local sign-out.
    /// Run before any remote work so an interrupted sign-out or cold restart
    /// cannot reopen a previously presented session from the SDK cache.
    private static func suppressProductSession(_ account: ProductAccount) -> Bool {
        guard account == productAccount else { return false }
        let key = rejectedProductSessionKey(account)
        #if DEBUG && targetEnvironment(simulator)
        if !isClerkConfigured, ReaderPodLoopbackSession.active != nil {
            rejectedFixtureSessionKey = key
            return true
        }
        #endif
        guard let expires = accountSessionExpires else { return false }
        var values = UserDefaults.standard.dictionary(forKey: rejectedProductSessionsKey) ?? [:]
        let now = Date().timeIntervalSince1970
        values = values.filter { ($0.value as? Double ?? 0) > now }
        values[key] = expires.timeIntervalSince1970
        UserDefaults.standard.set(values, forKey: rejectedProductSessionsKey)
        return true
    }

    static var accountSessionExpires: Date? {
        guard productAccount != nil else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if !isClerkConfigured, ReaderPodLoopbackSession.active != nil {
            return .distantFuture
        }
        #endif
        guard isClerkConfigured else { return nil }
        return Clerk.shared.session?.expireAt
    }

    /// A previously verified local opening belongs to this SDK tenant, API,
    /// subject, session and expiry. It is not a credential.
    static func pairedShareScope(for account: ProductAccount, apiURL: URL, expiry: Date) -> UUID? {
        guard account == productAccount, apiURL == apiBaseURL, expiry == accountSessionExpires,
              expiry > Date() else { return nil }
        let tenant: String
        if isClerkConfigured,
           let key = Bundle.main.object(forInfoDictionaryKey: "CLERK_PUBLISHABLE_KEY") as? String,
           !key.isEmpty {
            tenant = key
        } else {
            #if DEBUG && targetEnvironment(simulator)
            guard ReaderPodLoopbackSession.active?.subject == account.subject else { return nil }
            tenant = "isolated-loopback"
            #else
            return nil
            #endif
        }
        guard let bytes = try? JSONEncoder().encode([
            "readerpod-paired-local-opening-v1", tenant, apiURL.absoluteString, account.subject, account.session,
            String(expiry.timeIntervalSince1970.bitPattern),
        ]) else { return nil }
        let digest = Array(LocatorBuilder.sha256Hex(String(decoding: bytes, as: UTF8.self)).prefix(32))
        guard digest.count == 32 else { return nil }
        let parts = [String(digest[0..<8]), String(digest[8..<12]), String(digest[12..<16]),
                     String(digest[16..<20]), String(digest[20..<32])]
        return UUID(uuidString: parts.joined(separator: "-"))
    }

    public static var currentUserID: String? { productAccount?.subject }

    static func observeProductAccountChanges(_ refresh: @MainActor () -> Void) async {
        guard isClerkConfigured else { return }
        for await event in Clerk.shared.auth.events {
            guard !Task.isCancelled else { return }
            switch event {
            case .sessionChanged, .signedOut, .accountDeleted:
                refresh()
            default: break
            }
        }
    }

    public static var currentUserEmail: String? {
        guard !AppleSessionBoundary.shared.locked else { return nil }
        guard isClerkConfigured else { return nil }
        return Clerk.shared.user?.primaryEmailAddress?.emailAddress
    }

    public nonisolated static var apiBaseURL: URL {
        #if DEBUG && targetEnvironment(simulator)
        if let session = ReaderPodLoopbackSession.active { return session.endpoint }
        #endif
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

    // No SDK startup until queued delivery and durable withdrawal can both
    // be enforced. A stored opt-in must never reopen this held capability.
    static let isOptionalAnalyticsAvailable = false

    public static var isTelemetryEnabled: Bool {
        AnalyticsConsent.effective(in: .standard, available: isOptionalAnalyticsAvailable)
    }

    public static func setTelemetryEnabled(_ enabled: Bool) {
        guard isOptionalAnalyticsAvailable else { return }
        AnalyticsConsent.update(enabled, in: .standard)
        // Close the local gate before any queued SDK work, including a delayed flag callback.
        postHogCaptureGate.withLock { $0.enabled = enabled }
        reliabilityTelemetry.setEnabled(enabled)
        if enabled {
            configureAnalyticsIfNeeded()
        } else {
            cachedPostHogFeatureFlags = [:]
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
        postHogCaptureGate.withLock { $0.enabled = telemetryEnabled }

        if let clerkKey = Bundle.main.object(forInfoDictionaryKey: "CLERK_PUBLISHABLE_KEY") as? String,
           !clerkKey.isEmpty
        {
            Clerk.configure(publishableKey: clerkKey)
            isClerkConfigured = true
        }

        if !needsProductionOwnerReceipt, let key = revenueCatSDKKey {
            Purchases.configure(withAPIKey: key)
        }

        configureAnalyticsIfNeeded()
    }

    /// Build without initializing the SDK: tests can inspect the real options offline.
    static func analyticsConfiguration(projectToken: String, host: String) -> PostHogConfig {
        let config = PostHogConfig(projectToken: projectToken, host: host)
        // Only opt-in diagnostics and explicit, sanitized product events. Do not
        // auto-register push handles, capture notification bodies or infer location.
        config.errorTrackingConfig.autoCapture = true
        config.disableGeoIp = true
        config.enableSwizzling = false
        config.captureApplicationLifecycleEvents = false
        config.captureScreenViews = false
        config.sendFeatureFlagEvent = false
        #if os(iOS)
        config.capturePushNotificationSubscriptions = false
        config.capturePushNotificationOpened = false
        config.sessionReplay = false
        config.surveys = false
        #endif
        return config
    }

    // Setup itself can restore queued events and start timers. No SDK or key
    // lookup can precede this testable, first-use boundary.
    static func authorizeOptionalAnalytics(in defaults: UserDefaults, start: () -> Void) {
        guard AnalyticsConsent.effective(in: defaults, available: isOptionalAnalyticsAvailable),
              !isPostHogConfigured else { return }
        start()
    }

    private static func configureAnalyticsIfNeeded() {
        authorizeOptionalAnalytics(in: .standard, start: startOptionalAnalytics)
    }

    private static func startOptionalAnalytics() {
        if let phToken = Bundle.main.object(forInfoDictionaryKey: "POSTHOG_PROJECT_TOKEN") as? String,
           !phToken.isEmpty
        {
            let phHost = (Bundle.main.object(forInfoDictionaryKey: "POSTHOG_HOST") as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "https://us.i.posthog.com"
            let config = analyticsConfiguration(projectToken: phToken, host: phHost)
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
            guard postHogCaptureGate.withLock({ $0.configured && $0.enabled }) else { return }
            var resolved: [String: FeatureFlagValue] = [:]
            for flag in ReaderPodFeatureFlag.allCases {
                if let value = FeatureFlagEvaluator.parseRemoteObject(PostHogSDK.shared.getFeatureFlag(flag.rawValue, sendFeatureFlagEvent: false)) {
                    resolved[flag.rawValue] = value
                }
            }
            Task { @MainActor in
                guard isTelemetryEnabled else { return }
                cachedPostHogFeatureFlags = resolved
            }
        }
    }

    /// Evaluates a remote PostHog feature flag / kill-switch with fail-safe local defaults.
    /// Honors local QA overrides first, then the latest asynchronously refreshed PostHog snapshot,
    /// then `flag.defaultValue` while PostHog is unconfigured/offline or its first snapshot is pending.
    public static func isFeatureEnabled(_ flag: ReaderPodFeatureFlag) -> Bool {
        let provider: (any FeatureFlagRemoteProvider)? = isPostHogConfigured && isTelemetryEnabled
            ? PostHogFeatureFlagProvider(cachedValues: cachedPostHogFeatureFlags)
            : nil
        let evaluator = FeatureFlagEvaluator(
            provider: provider,
            overrides: featureFlagOverrides
        )
        let enabled = evaluator.isEnabled(flag)
        if isPostHogConfigured, isTelemetryEnabled, cachedPostHogFeatureFlags[flag.rawValue] != nil {
            postHogDispatchQueue.async {
                guard postHogCaptureGate.withLock({ $0.enabled }) else { return }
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
        guard isPostHogConfigured, isTelemetryEnabled else { return }
        postHogDispatchQueue.async {
            guard postHogCaptureGate.withLock({ $0.enabled }) else { return }
            PostHogSDK.shared.reloadFeatureFlags {
                refreshPostHogFeatureFlagCache()
            }
        }
    }

    /// Only known outcomes and aggregates cross the legacy bridge. A bare
    /// hostname, a voice ID or a custom shelf can pass a generic URL filter.
    static func legacyTelemetryProperties(
        event: String, source: [String: Any]
    ) -> [String: ReliabilityPropertyValue]? {
        var result: [String: ReliabilityPropertyValue] = [:]
        func choice(_ key: String, _ choices: [String]) {
            guard let raw = source[key] as? String, choices.contains(raw) else { return }
            result[key] = .string(raw)
        }
        func count(_ key: String, _ range: ClosedRange<Int>) {
            guard let value = source[key] as? Int, range.contains(value) else { return }
            result[key] = .int(value)
        }
        func errorCategory() {
            let raw = source["error_category"] as? String ?? ""
            let category = ReliabilityErrorCategory(rawValue: raw)?.rawValue
                ?? ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(raw)
            result["error_category"] = .string(category)
        }
        switch event {
        case "author_feed_load_failed":
            errorCategory()
            count("http_status", 100...599)
        case "tts_synthesis_failed":
            errorCategory()
            choice("context", ["voice_preview"])
            choice("provider", TTSProviderKind.allCases.map(\.rawValue))
            count("attempt", 1...10)
            count("char_count", 0...1_000_000)
        case "tts_voice_fallback":
            choice("requested_provider", TTSProviderKind.allCases.map(\.rawValue))
            choice("resolved_provider", ["edge_tts_fallback"])
        case "discover_signal_sent":
            choice("signal", ["open", "save", "thumbs_down", "dismiss", "undo_not_interested"])
            guard result["signal"] != nil else { return nil }
        case "ios_metrickit_metrics", "ios_metrickit_diagnostic":
            choice("granularity", ["daily_device_aggregate"])
            choice("device_class", ["iphone", "ipad", "mac", "simulator", "unknown"])
            choice("scroll_hitch_budget_status", ["green", "warning", "exceeded"])
            choice("diagnostic_kind", ["crash", "hang", "cpu_exception", "disk_write_exception", "scroll_hitch_regression"])
            if let reason = source["termination_reason"] as? String {
                result["termination_reason"] = .string(ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(reason))
            }
            // MetricKit values arrive as strings. Re-encode only finite measurements;
            // never send arbitrary labels, crash text, device names or identifiers.
            for key in [
                "payload_window_seconds", "sample_count", "launch_sample_count", "responsiveness_sample_count",
                "launch_time_to_first_draw_ms", "launch_resume_time_ms", "launch_optimized_first_draw_ms",
                "responsiveness_hang_time_ms", "scroll_hitch_time_ratio", "peak_memory_mb",
                "avg_suspended_memory_mb", "cumulative_cpu_time_ms", "cumulative_disk_writes_mb",
                "signal", "exception_type", "hang_duration_ms", "cpu_time_ms", "sampled_time_ms", "disk_writes_mb"
            ] {
                guard let raw = source[key] as? String, let number = Double(raw),
                      number.isFinite, number >= 0, number <= 1_000_000_000 else { continue }
                result[key] = .string(Int(raw).map { String($0) } ?? String(number))
            }
        default:
            return nil
        }
        return result
    }

    public static func track(_ event: String, properties: [String: Any] = [:]) {
        guard isPostHogConfigured, isTelemetryEnabled,
              let safe = legacyTelemetryProperties(event: event, source: properties) else { return }
        enqueuePostHogCapture(event: event, properties: safe)
    }

    public static func trackAuthorFeedLoadFailed(
        domain _: String,
        author _: String,
        reason: String,
        httpStatus: Int? = nil
    ) {
        var properties: [String: Any] = ["error_category": reason]
        if let httpStatus {
            properties["http_status"] = httpStatus
        }
        track("author_feed_load_failed", properties: properties)
    }

    private struct ClerkIdentityLease: Equatable {
        let subject: String
        let session: String
        let generation: UInt64
    }

    private static var identityGeneration: UInt64 = 0
    private static var confirmedBillingLease: ClerkIdentityLease?
    private static var confirmedBillingIdentity: String?
    private static var billingTransitionClosed = false
    private static var activeBillingOperations = 0
    private static var billingIdentityTask: Task<Void, Never>?

    private static var revenueCatSDKKey: String? {
        guard let key = Bundle.main.object(forInfoDictionaryKey: "REVENUECAT_PUBLIC_API_KEY") as? String,
              !key.isEmpty else { return nil }
        return key
    }

    private static var needsProductionOwnerReceipt: Bool {
        apiBaseURL.host?.lowercased() == "getreaderpod.app"
    }

    private static var currentClerkIdentityLease: ClerkIdentityLease? {
        guard isClerkConfigured, !billingTransitionClosed, let subject = currentUserID, let session = Clerk.shared.session?.id else { return nil }
        return ClerkIdentityLease(subject: subject, session: session, generation: identityGeneration)
    }

    static var billingIdentityIsCurrent: Bool {
        guard !AppleSessionBoundary.shared.locked else { return false }
        guard needsProductionOwnerReceipt else { return true }
        guard Purchases.isConfigured, let confirmedBillingIdentity,
              let confirmedBillingLease, confirmedBillingLease == currentClerkIdentityLease else { return false }
        return Purchases.shared.appUserID == confirmedBillingIdentity
    }

    /// In-memory, account-scoped pending notice only. This is never an entitlement.
    struct PaywallBillingLease: Equatable {
        fileprivate let subject: String
        fileprivate let session: String
        fileprivate let generation: UInt64
        fileprivate let sdkIdentity: String
    }

    private static var pendingApprovalSubjects = Set<String>()

    static var paywallBillingLease: PaywallBillingLease? {
        guard Purchases.isConfigured, billingIdentityIsCurrent,
              let lease = currentClerkIdentityLease else { return nil }
        return PaywallBillingLease(subject: lease.subject, session: lease.session,
                                   generation: lease.generation, sdkIdentity: Purchases.shared.appUserID)
    }

    static var hasPendingPurchaseApproval: Bool {
        guard let lease = paywallBillingLease else { return false }
        return pendingApprovalSubjects.contains(lease.subject)
    }

    static func recordPendingPurchaseApproval(_ lease: PaywallBillingLease) {
        guard paywallBillingLease == lease else { return }
        pendingApprovalSubjects.insert(lease.subject)
    }

    static func clearPendingPurchaseApproval(_ lease: PaywallBillingLease) {
        guard paywallBillingLease == lease else { return }
        pendingApprovalSubjects.remove(lease.subject)
    }

    /// Local session/cache scoping still uses the raw Clerk session. Never use it
    /// as the durable subscription identity after switching Clerk issuers.
    public static func syncAuthenticatedIdentity() async {
        if let email = currentUserEmail, !email.isEmpty {
            UserDefaults.standard.set(email, forKey: accountEmailDefaultsKey)
        }
        guard let userID = currentUserID, !userID.isEmpty else { return }
        if needsProductionOwnerReceipt {
            // No analytics alias from either Clerk subject or the billing identity;
            // analytics identity is a separately consented, purpose-limited contract.
            await synchronizeProductionBillingIdentity()
            return
        }
        if Purchases.isConfigured {
            _ = try? await Purchases.shared.logIn(userID)
        }
    }

    private static func synchronizeProductionBillingIdentity() async {
        guard let key = revenueCatSDKKey, let lease = currentClerkIdentityLease,
              !billingIdentityIsCurrent else { return }
        let preceding = billingIdentityTask
        let task = Task { @MainActor in
            await preceding?.value
            guard currentClerkIdentityLease == lease, activeBillingOperations == 0,
                  !billingIdentityIsCurrent else { return }
            confirmedBillingLease = nil
            confirmedBillingIdentity = nil
            let client = ReaderPodAPIClient(baseURL: apiBaseURL, tokenProvider: ClerkAuthTokenProvider())
            guard let authorized = try? await client.authorizedSnapshot(),
                  currentClerkIdentityLease == lease,
                  let receipt = try? await authorized.sessionOwnerReceipt(),
                  currentClerkIdentityLease == lease, activeBillingOperations == 0 else { return }
            // Configure production directly with the verified custom ID, never
            // anonymously. Do not auto-alias a pre-existing anonymous SDK ID.
            if !Purchases.isConfigured {
                Purchases.configure(withAPIKey: key, appUserID: receipt.billingIdentity)
            } else if Purchases.shared.appUserID != receipt.billingIdentity {
                guard !Purchases.shared.appUserID.hasPrefix("$RCAnonymousID:"),
                      (try? await Purchases.shared.logIn(receipt.billingIdentity)) != nil else { return }
            }
            guard currentClerkIdentityLease == lease,
                  Purchases.shared.appUserID == receipt.billingIdentity else { return }
            confirmedBillingIdentity = receipt.billingIdentity
            confirmedBillingLease = lease
        }
        billingIdentityTask = task
        await task.value
    }

    /// Shared by subscription summary, paywall and purchase controls. A held or
    /// stale identity cannot issue an SDK call or commit its returned data.
    static func withBillingAuthority<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        if needsProductionOwnerReceipt && !billingIdentityIsCurrent {
            await synchronizeProductionBillingIdentity()
        }
        guard Purchases.isConfigured, billingIdentityIsCurrent else { throw ProPurchaseError.notConfigured }
        let lease = currentClerkIdentityLease
        if needsProductionOwnerReceipt { activeBillingOperations += 1 }
        defer { if needsProductionOwnerReceipt { activeBillingOperations -= 1 } }
        let value = try await operation()
        guard (!needsProductionOwnerReceipt || lease == currentClerkIdentityLease),
              billingIdentityIsCurrent else { throw ProPurchaseError.notConfigured }
        return value
    }

    private static func holdProductionBillingIdentity() async {
        guard needsProductionOwnerReceipt else { return }
        billingTransitionClosed = true
        identityGeneration &+= 1
        confirmedBillingLease = nil
        confirmedBillingIdentity = nil
        await billingIdentityTask?.value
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

    struct GoogleSignInReceipt: Equatable {
        let subject: String
        let sessionID: String

        init?(subject: String?, sessionSubject: String?, sessionID: String?,
              isActive: Bool, expiresAt: Date, now: Date) {
            guard isActive, expiresAt > now, let subject, !subject.isEmpty, subject == sessionSubject,
                  let sessionID, !sessionID.isEmpty else { return nil }
            self.subject = subject
            self.sessionID = sessionID
        }

        func confirms(createdSessionID: String?) -> Bool {
            createdSessionID == sessionID
        }

        func matches(_ account: ProductAccount?) -> Bool {
            account?.subject == subject && account?.session == sessionID
        }
    }

    private static var activeGoogleSignInReceipt: GoogleSignInReceipt? {
        guard isClerkConfigured, let session = Clerk.shared.session else { return nil }
        return .init(subject: Clerk.shared.user?.id, sessionSubject: session.user?.id, sessionID: session.id,
                     isActive: session.status == .active, expiresAt: session.expireAt, now: Date())
    }

    /// Resume an already active product login; fresh OAuth must prove its own session.
    /// Returns false on cancellation without reporting a successful sign-in.
    public static func signInWithGoogle(reauthenticate: Bool = false) async throws -> Bool {
        configureIfNeeded()
        guard isClerkConfigured else { throw AccountActionError.notConfigured }
        do {
            try Task.checkCancellation()
            if !reauthenticate, let existing = activeGoogleSignInReceipt {
                guard let owner = productAccount, existing.matches(owner)
                else { throw AccountActionError.googleSignInIncomplete }
                await syncAuthenticatedIdentity()
                try Task.checkCancellation()
                guard productAccount == owner, activeGoogleSignInReceipt == existing
                else { throw AccountActionError.googleSignInIncomplete }
                return true
            }
            if reauthenticate, Clerk.shared.session != nil {
                try await Clerk.shared.auth.signOut()
                try Task.checkCancellation()
            }
            let result = try await Clerk.shared.auth.signInWithOAuth(provider: .google)
            try Task.checkCancellation()
            let createdSessionID: String?
            switch result {
            case .signIn(let signIn):
                createdSessionID = signIn.status == .complete ? signIn.createdSessionId : nil
            case .signUp(let signUp):
                createdSessionID = signUp.status == .complete ? signUp.createdSessionId : nil
            }
            guard let receipt = activeGoogleSignInReceipt, receipt.confirms(createdSessionID: createdSessionID)
            else { throw AccountActionError.googleSignInIncomplete }
            let owner = ProductAccount(subject: receipt.subject, session: receipt.sessionID, epoch: identityGeneration)
            guard !isRejectedProductAccount(owner), reauthenticate || productAccount == owner
            else { throw AccountActionError.googleSignInIncomplete }
            await syncAuthenticatedIdentity()
            try Task.checkCancellation()
            guard activeGoogleSignInReceipt == receipt, identityGeneration == owner.epoch,
                  !isRejectedProductAccount(owner), reauthenticate || productAccount == owner
            else { throw AccountActionError.googleSignInIncomplete }
            return true
        } catch {
            if isUserCancelledAuthError(error) { return false }
            throw error
        }
    }

    /// Returns `true` if sign-in completed, `false` if the user cancelled (no error alert should be shown).
    public static func signInWithApple(reauthenticate: Bool = false) async throws -> Bool {
        configureIfNeeded()
        guard isClerkConfigured else { throw AccountActionError.notConfigured }
        if reauthenticate {
            if Clerk.shared.user != nil {
                try? await Clerk.shared.auth.signOut()
            }
        } else if Clerk.shared.user != nil {
            await syncAuthenticatedIdentity()
            return true
        }
        do {
            try await establishAppleSession()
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
                        try await establishAppleSession()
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

    private static var verifiedSession: AppleSessionBoundary.Scope? {
        guard isClerkConfigured, let session = Clerk.shared.session, session.status == .active,
              session.expireAt > Date(), let user = Clerk.shared.user, session.user?.id == user.id,
              !user.id.isEmpty, !session.id.isEmpty else { return nil }
        let accounts = user.verifiedExternalAccounts.map { (provider: $0.provider, id: $0.providerUserId) }
        return .init(
            owner: ErasureTicket.binding(endpoint: erasureEndpoint, subject: user.id),
            session: session.id,
            appleID: AppleSessionBoundary.Scope.uniqueAppleID(accounts)
        )
    }

    /// Clerk.shared asserts when touched before configure. Capture active
    /// session and owner on the main actor, including across getToken's await.
    /// A retired or switched lease must not borrow the replacement token.
    fileprivate static func activeClerkToken() async throws -> String? {
        guard !Task.isCancelled, isClerkConfigured, !AppleSessionBoundary.shared.locked,
              let scope = verifiedSession, let account = productAccount else { return nil }
        let generation = identityGeneration
        guard let token = try await Clerk.shared.auth.getToken(), !token.isEmpty,
              !Task.isCancelled, isClerkConfigured, !AppleSessionBoundary.shared.locked,
              generation == identityGeneration, scope == verifiedSession, productAccount == account else { return nil }
        return token
    }

    private static func scopedCredential(endpoint: URL, owner: String, routes: [String]) async throws -> String? {
        let base = apiBaseURL
        guard !Task.isCancelled, !owner.isEmpty, currentUserID == owner,
              endpoint.host != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.fragment == nil,
              var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil
        guard let route = parts.url, routes.contains(where: { base.appendingPathComponent($0) == route }) else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if let session = ReaderPodLoopbackSession.active {
            return session.subject == owner && session.accepts(endpoint) ? session.fixtureCredential : nil
        }
        #endif
        guard base.scheme == "https", base.user == nil, base.password == nil,
              let token = try await activeClerkToken(), currentUserID == owner else { return nil }
        return token
    }

    static func connectionVerifier(for owner: String?) -> (@MainActor @Sendable () -> Bool)? {
        guard !AppleSessionBoundary.shared.locked, !billingTransitionClosed,
              owner == currentUserID else { return nil }
        let generation = identityGeneration
        let lease = currentClerkIdentityLease
        guard owner == nil || lease?.subject == owner else { return nil }
        return {
            !AppleSessionBoundary.shared.locked && !billingTransitionClosed && generation == identityGeneration
                && currentUserID == owner && currentClerkIdentityLease == lease
        }
    }

    enum FirstPartyRead: Sendable {
        case feed, author, publisher, voices, artwork

        fileprivate func allows(_ method: String, _ path: [String]) -> Bool {
            switch self {
            case .feed: return method == "POST" && path == ["feeds", "fetch"]
            case .publisher: return method == "GET" && path == ["publishers", "brand"]
            case .voices: return method == "GET" && path == ["reader-audio", "audio", "voices"]
            case .author:
                if method == "POST" { return path == ["authors", "batch"] }
                guard method == "GET", path.first == "authors", path.count >= 2,
                      !["batch", "cold-start", "enrich", "avatar"].contains(path[1]) else { return false }
                return path.count == 2 || (path.count == 3 && path[2] == "articles")
            case .artwork:
                guard method == "GET", path.count >= 3 else { return false }
                return Array(path.prefix(2)) == ["authors", "avatar"] ||
                       Array(path.prefix(2)) == ["publishers", "asset"]
            }
        }
    }

    // Nonisolated so synchronous first-frame image-cache lookups can decline
    // API objects before checking a shared memory cache.
    nonisolated static func isFirstPartyAPILocation(_ endpoint: URL) -> Bool {
        let base = apiBaseURL
        guard let target = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let root = URLComponents(url: base, resolvingAgainstBaseURL: false),
              target.scheme == root.scheme, target.host?.lowercased() == root.host?.lowercased(),
              target.host != nil, target.port == root.port else { return false }
        let prefix = root.percentEncodedPath.hasSuffix("/") ? root.percentEncodedPath : root.percentEncodedPath + "/"
        return target.percentEncodedPath.hasPrefix(prefix)
    }

    nonisolated static func firstPartyAPIPath(_ endpoint: URL) -> [String]? {
        guard isFirstPartyAPILocation(endpoint),
              let target = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let root = URLComponents(url: apiBaseURL, resolvingAgainstBaseURL: false),
              target.user == nil, target.password == nil, target.fragment == nil,
              root.user == nil, root.password == nil else { return nil }
        let prefix = root.percentEncodedPath.hasSuffix("/") ? root.percentEncodedPath : root.percentEncodedPath + "/"
        let tail = target.percentEncodedPath.dropFirst(prefix.count)
        let segments = tail.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty, segments.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95
            }
        }) else { return nil }
        return segments.map(String.init)
    }

    static func signedProductRead(
        _ original: URLRequest, purpose: FirstPartyRead
    ) async throws -> (URLRequest, ProductAccount) {
        guard let account = productAccount, let endpoint = original.url,
              let components = firstPartyAPIPath(endpoint),
              purpose.allows(original.httpMethod ?? "GET", components),
              original.value(forHTTPHeaderField: "Authorization") == nil else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let token = try await scopedCredential(endpoint: endpoint, owner: account.subject,
                    routes: [components.joined(separator: "/")]),
              productAccount == account, !Task.isCancelled else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = original
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(nil, forHTTPHeaderField: "Referer")
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return (request, account)
    }

    static func dataForProductRead(
        _ original: URLRequest, purpose: FirstPartyRead,
        client: ResilientHTTPClient = .shared
    ) async throws -> (Data, URLResponse) {
        let (request, account) = try await signedProductRead(original, purpose: purpose)
        let value = try await client.dataOnce(for: request)
        // Exact same URL and account; nothing is installed after sign-out.
        guard productAccount == account, value.1.url == request.url, !Task.isCancelled
        else { throw CancellationError() }
        if let http = value.1 as? HTTPURLResponse,
           fenceRejectedProductRequest(account, request: request, data: value.0, response: http) {
            throw URLError(.userAuthenticationRequired)
        }
        return value
    }

    static func connectionCredential(endpoint: URL, owner: String) async throws -> String? {
        guard endpoint.query == nil else { return nil }
        return try await scopedCredential(endpoint: endpoint, owner: owner, routes: [
            "integrations/sync/readwise"
        ])
    }

    static func discoverCredential(endpoint: URL?, owner: String) async throws -> String? {
        guard let endpoint else { return nil }
        return try await scopedCredential(endpoint: endpoint, owner: owner, routes: [
            "discover/feed", "discover/preferences", "discover/signals", "discover/related",
            "discover/preferences/commands-v1"
        ])
    }

    static func mediaCredential(endpoint: URL) async throws -> String? {
        guard let owner = currentUserID, endpoint.query == nil else { return nil }
        return try await scopedCredential(endpoint: endpoint, owner: owner, routes: [
            "reader-audio/audio/transcribe", "reader-audio/audio/synthesize"
        ])
    }

    private static func establishAppleSession() async throws {
        let result = try await Clerk.shared.auth.signInWithApple()
        let created: String?
        switch result {
        case .signIn(let signIn): created = signIn.status == .complete ? signIn.createdSessionId : nil
        case .signUp(let signUp): created = signUp.status == .complete ? signUp.createdSessionId : nil
        }
        try Task.checkCancellation()
        guard let scope = verifiedSession, created == scope.session else { throw AccountActionError.notSignedIn }
        AppleSessionBoundary.shared.recordAppleSignIn(createdSession: created, current: scope)
    }

    static func recoverVerifiedSession(appleOrigin: Bool) async -> Bool {
        let boundary = AppleSessionBoundary.shared
        guard let scope = verifiedSession, let subject = Clerk.shared.user?.id,
              let lockedOwner = boundary.lockedOwner, lockedOwner == scope.owner else { return false }
        let owner = ProductAccount(subject: subject, session: scope.session, epoch: identityGeneration)
        guard !isRejectedProductAccount(owner) else { return false }
        let erasure = await ErasureReceiptLookup.current()
        guard !Task.isCancelled, verifiedSession == scope, identityGeneration == owner.epoch,
              boundary.lockedOwner == lockedOwner, !isRejectedProductAccount(owner) else { return false }
        return boundary.recover(afterSignIn: scope, erasure: erasure, appleOrigin: appleOrigin)
    }

    static func checkAppleAuthorization(store: ReaderPodAppStore) async {
        #if DEBUG
        if ReaderPodIsolatedAcceptance.requested { return }
        #endif
        configureIfNeeded()
        await AppleSessionBoundary.shared.recheck(
            current: { verifiedSession },
            confirmedRevoked: { await AppleSessionBoundary.isRevoked($0) }
        ) { revoked in
            ReaderCloudSharing.shared.reset()
            store.audioPlayer.stop()
            store.isProEntitled = false
            store.reconcileAuthenticationState()
            await holdProductionBillingIdentity()
            defer { billingTransitionClosed = false }
            // Clerk may optimize single-session sign-out. Do not issue it
            // if another session has become current while billing quiesced.
            guard verifiedSession == revoked else { return }
            try? await Clerk.shared.auth.signOut(sessionId: revoked.session)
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
        // Production restore must be user-initiated; avoid automatic StoreKit repair
        // while moving between Clerk issuers.
        if needsProductionOwnerReceipt { return await refreshProEntitlement() }
        guard Purchases.isConfigured else { return false }
        do {
            let info = try await Purchases.shared.customerInfo()
            if try ReaderPodProPolicy.entitlement(in: info) != nil {
                return true
            }
            // Reinstall safeguard: if StoreKit 2 already holds a verified active entitlement for our products,
            // silently sync purchases with RevenueCat without prompting a StoreKit login sheet.
            var hasVerifiedStoreKitEntitlement = false
            for await result in Transaction.currentEntitlements {
                if case .verified(let transaction) = result,
                   ReaderPodProPolicy.validTerm(
                       product: transaction.productID, purchased: transaction.purchaseDate,
                       expires: transaction.expirationDate, at: Date()
                   ),
                   transaction.revocationDate == nil {
                    hasVerifiedStoreKitEntitlement = true
                    break
                }
            }
            if hasVerifiedStoreKitEntitlement {
                let synced = try await Purchases.shared.syncPurchases()
                return try ReaderPodProPolicy.entitlement(in: synced) != nil
            }
            return false
        } catch {
            return false
        }
    }

    public static func signOut() async {
        AppleSessionBoundary.shared.forgetActiveOrigin()
        ReaderCloudSharing.shared.reset()
        configureIfNeeded()
        let closingSession = isClerkConfigured ? Clerk.shared.session?.id : nil
        if let account = productAccount { _ = suppressProductSession(account) }
        await holdProductionBillingIdentity()
        defer { billingTransitionClosed = false }
        if let closingSession {
            try? await Clerk.shared.auth.signOut(sessionId: closingSession)
        }
        if !needsProductionOwnerReceipt, Purchases.isConfigured {
            _ = try? await Purchases.shared.logOut()
        }
        if isPostHogConfigured {
            postHogDispatchQueue.async {
                PostHogSDK.shared.reset()
            }
        }
        reliabilityTelemetry.reset()
        UserDefaults.standard.removeObject(forKey: accountEmailDefaultsKey)
    }

    private static var erasureEndpoint: URL {
        let base = apiBaseURL.path.hasSuffix("/v1") ? apiBaseURL : apiBaseURL.appendingPathComponent("v1")
        return base.appendingPathComponent("sync").appendingPathComponent("account")
            .appendingPathComponent("erasure-requests")
    }

    static func pendingErasure() async throws -> ErasureTicket? {
        let owner = currentUserID
        let lock = AppleSessionBoundary.shared.lockedOwner
        let ticket = try await ErasureTicketStore.shared.read(endpoint: erasureEndpoint, subject: owner, lockedOwner: lock)
        guard owner == currentUserID, lock == AppleSessionBoundary.shared.lockedOwner else {
            throw AccountActionError.notSignedIn
        }
        return ticket
    }

    static func requestAccountErasure() async throws -> ErasureTicket {
        configureIfNeeded()
        guard isClerkConfigured, let lease = currentClerkIdentityLease else {
            throw AccountActionError.notSignedIn
        }
        if let pending = try await pendingErasure() { return pending }
        let token = try await Clerk.shared.auth.getToken()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty, currentClerkIdentityLease == lease,
              erasureEndpoint.scheme == "https" else { throw AccountDeletionError.missingAuthToken }
        var request = URLRequest(url: erasureEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = try JSONEncoder().encode([
            "policy": ErasureResponse.supportedPolicy,
            "confirmation_phrase": "DELETE MY ACCOUNT"
        ])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let response = try await ErasureTransport.send(request, expectedJob: nil)
        guard let capability = response.receipt, let estimate = response.estimate else {
            throw AccountDeletionError.serverErasureFailed(statusCode: nil)
        }
        let ticket = ErasureTicket(
            job: response.jobID, capability: capability,
            estimatedCompletion: Date(timeIntervalSince1970: TimeInterval(estimate)),
            binding: ErasureTicket.binding(endpoint: erasureEndpoint, subject: lease.subject),
            endpoint: erasureEndpoint
        )
        // Persist the job-specific capability even if sign-out raced this request.
        // Never use a receipt for one account to clear another account's data.
        try await ErasureTicketStore.shared.save(ticket)
        guard lease == currentClerkIdentityLease else { throw AccountActionError.notSignedIn }
        return ticket
    }

    /// A guest receipt can check status only. A local erasure requires a
    /// current, fully matched signed owner before crossing any await.
    static func localErasureOwner(_ ticket: ErasureTicket) throws -> String {
        guard let lease = currentClerkIdentityLease,
              currentUserID == lease.subject, AppleSessionBoundary.shared.lockedOwner == nil,
              erasureEndpoint.scheme == "https",
              ticket.matches(endpoint: erasureEndpoint, subject: lease.subject),
              let owner = ReadingProjection.ownerKey(lease.subject)
        else { throw AccountActionError.notSignedIn }
        return owner
    }

    static func checkAccountErasure(_ ticket: ErasureTicket) async throws -> ErasureResponse.State {
        let lease = currentClerkIdentityLease
        let initialOwner = currentUserID
        let lock = AppleSessionBoundary.shared.lockedOwner
        guard (initialOwner == nil || lease != nil),
              ticket.matches(endpoint: erasureEndpoint, subject: initialOwner, lockedOwner: lock),
              erasureEndpoint.scheme == "https" else { throw AccountActionError.notSignedIn }
        var request = URLRequest(url: erasureEndpoint.appendingPathComponent(ticket.job.uuidString.lowercased()))
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(ticket.capability, forHTTPHeaderField: "X-ReaderPod-Erasure-Receipt")
        let response = try await ErasureTransport.send(request, expectedJob: ticket.job)
        guard lease == currentClerkIdentityLease, initialOwner == currentUserID,
              lock == AppleSessionBoundary.shared.lockedOwner else {
            throw AccountActionError.notSignedIn
        }
        return response.status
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
            if needsProductionOwnerReceipt {
                // Stream delivery may belong to an earlier SDK identity.
                onUpdate(await refreshProEntitlement())
            } else {
                onUpdate((try? ReaderPodProPolicy.entitlement(in: info)) != nil)
            }
        }
        #endif
    }

    public static func refreshProEntitlement() async -> Bool {
        do {
            let info = try await withBillingAuthority { try await Purchases.shared.customerInfo() }
            return try ReaderPodProPolicy.entitlement(in: info) != nil
        } catch {
            return false
        }
    }

    public static func purchasePro(isAnnual: Bool) async throws -> Bool {
        let offerings = try await withBillingAuthority { try await Purchases.shared.offerings() }
        guard let currentOffering = offerings.current else {
            throw ProPurchaseError.noOfferingAvailable
        }
        let targetPackage: Package? = isAnnual
            ? (currentOffering.annual ?? currentOffering.availablePackages.first(where: { $0.packageType == .annual }))
            : (currentOffering.monthly ?? currentOffering.availablePackages.first(where: { $0.packageType == .monthly }))
        guard let targetPackage,
              targetPackage.storeProduct.productIdentifier == (isAnnual ? ReaderPodProPolicy.annual : ReaderPodProPolicy.monthly) else {
            throw ProPurchaseError.packageUnavailable
        }
        return try await purchasePro(package: targetPackage) ?? false
    }

    /// nil preserves the provider's user-cancel result without unlocking Pro.
    public static func purchasePro(package: Package) async throws -> Bool? {
        guard ReaderPodProPolicy.canOffer(package) else { throw ProPurchaseError.packageUnavailable }
        let result = try await withBillingAuthority {
            guard !hasPendingPurchaseApproval else { throw ProPurchaseError.approvalPending }
            return try await Purchases.shared.purchase(package: package)
        }
        if result.userCancelled { return nil }
        return try ReaderPodProPolicy.entitlement(in: result.customerInfo) != nil
    }

    public static func restoreProPurchases() async throws -> Bool {
        let info = try await withBillingAuthority {
            guard !hasPendingPurchaseApproval else { throw ProPurchaseError.approvalPending }
            return try await Purchases.shared.restorePurchases()
        }
        return try ReaderPodProPolicy.entitlement(in: info) != nil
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
        try await LiveServicesManager.activeClerkToken()
    }
}

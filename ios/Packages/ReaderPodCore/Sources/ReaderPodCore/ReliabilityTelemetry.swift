import Foundation
import os

// MARK: - Canonical Reliability Telemetry Event Names & Controlled Enums

/// Versioned privacy-safe reliability & performance telemetry events (Issue #30).
/// Reuses existing PostHog SDK via `LiveServicesManager` — never introduces a second analytics SDK.
public enum ReliabilityTelemetryEventName: String, CaseIterable, Sendable {
    case readerOpen = "reader_open"
    case readerContentReady = "reader_content_ready"
    case readerLoadFailed = "reader_load_failed"
    case readerOpenCancelled = "reader_open_cancelled"
    case feedRefreshCompleted = "feed_refresh_completed"
    case articleImageLoadCompleted = "article_image_load_completed"
    case articleImageLoadFailed = "article_image_load_failed"
    case sourceAddStarted = "source_add_started"
    case sourceAddCompleted = "source_add_completed"
    case sourceAddFailed = "source_add_failed"
    case authorAvatarResolved = "author_avatar_resolved"
}

public enum ReliabilitySourceType: String, CaseIterable, Sendable {
    case web
    case rss
    case newsletter
    case xPost = "x_post"
    case xArticle = "x_article"
    case wechat
    case youtube
    case podcast
    case unknown

    public init(sourceType: SourceType, isNewsletter: Bool = false, isRSS: Bool = false) {
        if isNewsletter {
            self = .newsletter
            return
        }
        if isRSS {
            self = .rss
            return
        }
        switch sourceType {
        case .web: self = .web
        case .xPost: self = .xPost
        case .xArticle: self = .xArticle
        case .wechat: self = .wechat
        case .youtube: self = .youtube
        case .podcast: self = .podcast
        }
    }
}

public enum ReliabilityBodyCompleteness: String, CaseIterable, Sendable {
    case full
    case summaryOnly = "summary_only"
    case paywallPreview = "paywall_preview"
    case placeholder
    case partial
    case empty
}

public enum ReliabilityCacheHit: String, CaseIterable, Sendable {
    case memory
    case disk
    case network
    case none
    case unknown
}

public enum ReliabilityResult: String, CaseIterable, Sendable {
    case success
    case partial
    case failure
    case cancelled
    case fallback
}

public enum ReliabilityErrorCategory: String, CaseIterable, Sendable {
    case none
    case offline
    case timeout
    case http4xx = "http_4xx"
    case http5xx = "http_5xx"
    case network
    case parseFailed = "parse_failed"
    case decodeFailed = "decode_failed"
    case paywall
    case extractionEmpty = "extraction_empty"
    case invalidInput = "invalid_input"
    case cancelled
    case unknown

    /// Maps an arbitrary `Error` to a controlled privacy-safe enum value without leaking
    /// raw error descriptions, URLs, query parameters, or stack traces.
    public static func classify(_ error: any Error) -> ReliabilityErrorCategory {
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return .offline
            case .timedOut:
                return .timeout
            case .badURL, .unsupportedURL:
                return .invalidInput
            case .cannotDecodeRawData, .cannotDecodeContentData, .cannotParseResponse:
                return .decodeFailed
            default:
                return .network
            }
        }
        if error is DecodingError {
            return .decodeFailed
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            if nsError.code == NSURLErrorCancelled { return .cancelled }
            if nsError.code == NSURLErrorTimedOut { return .timeout }
            if nsError.code == NSURLErrorNotConnectedToInternet || nsError.code == NSURLErrorNetworkConnectionLost {
                return .offline
            }
            return .network
        }
        return .unknown
    }

    public static func fromHTTPStatus(_ statusCode: Int) -> ReliabilityErrorCategory {
        if (400...499).contains(statusCode) {
            return .http4xx
        }
        if (500...599).contains(statusCode) {
            return .http5xx
        }
        return .unknown
    }
}

public enum ReliabilityNetworkState: String, CaseIterable, Sendable {
    case online
    case offline
    case unknown

    public init(isOffline: Bool) {
        self = isOffline ? .offline : .online
    }
}

public enum ReliabilityDeviceClass: String, CaseIterable, Sendable {
    case iphone
    case ipad
    case mac
    case simulator
    case unknown
}

public enum ReliabilityReadyStage: String, CaseIterable, Sendable {
    case dataReady = "data_ready"
    case uiReady = "ui_ready"
}

public enum ReliabilityImageSurface: String, CaseIterable, Sendable {
    case articleHero = "article_hero"
    case articleInline = "article_inline"
    case discoverCard = "discover_card"
    case authorAvatar = "author_avatar"
    case fullScreen = "full_screen"
    case other
}

public enum ReliabilityAvatarResolutionSource: String, CaseIterable, Sendable {
    case verifiedPortrait = "verified_portrait"
    case cachedPortrait = "cached_portrait"
    case monogramFallback = "monogram_fallback"
    case faviconFallback = "favicon_fallback"
    case none
}

// MARK: - Typed Property Values & Environment Context

public enum ReliabilityPropertyValue: Equatable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    public var rawFoundationValue: Any {
        switch self {
        case .string(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .bool(let value): return value
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }
}

public struct ReliabilityTelemetryContext: Equatable, Sendable {
    public let schemaVersion: String
    public let appVersion: String
    public let appBuild: String
    public let osVersion: String
    public let deviceClass: ReliabilityDeviceClass
    public let environment: String

    public init(
        schemaVersion: String = "1.0.0",
        appVersion: String,
        appBuild: String,
        osVersion: String,
        deviceClass: ReliabilityDeviceClass,
        environment: String
    ) {
        self.schemaVersion = schemaVersion
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.osVersion = osVersion
        self.deviceClass = deviceClass
        self.environment = environment
    }

    public static let fallback = ReliabilityTelemetryContext(
        appVersion: "unknown",
        appBuild: "unknown",
        osVersion: "unknown",
        deviceClass: .unknown,
        environment: "unknown"
    )
}

// MARK: - Monotonic Operation Timer

/// Correlates a single user flow (e.g. reader open, feed refresh, source add) via a random
/// opaque `operation_id` UUID and monotonic `ContinuousClock` latency measurement.
public struct ReliabilityOperationTimer: Sendable, Equatable {
    public let operationID: String
    public let startedAt: ContinuousClock.Instant

    public init(
        operationID: String = UUID().uuidString.lowercased(),
        startedAt: ContinuousClock.Instant = ContinuousClock.now
    ) {
        self.operationID = operationID
        self.startedAt = startedAt
    }

    public func elapsedMilliseconds(now: ContinuousClock.Instant = ContinuousClock.now) -> Int {
        let elapsed = startedAt.duration(to: now)
        let components = elapsed.components
        let ms = Double(components.seconds) * 1_000.0
            + Double(components.attoseconds) / 1_000_000_000_000_000.0
        guard ms.isFinite else { return 0 }
        return max(0, Int(ms.rounded()))
    }
}

// MARK: - Privacy Allowlist & Runtime Sanitizer

/// Fail-closed privacy allowlist enforcing Issue #30 telemetry boundaries:
/// ZERO article bodies, titles, raw URLs/query strings, emails/senders, highlights/notes,
/// Folio prompts, tokens, or raw error strings/stack traces may ever leave the device.
public enum ReliabilityPrivacySanitizer {
    public static let maxSafeStringLength = 96

    public static let allowedPropertyKeys: Set<String> = [
        "schema_version",
        "operation_id",
        "source_type",
        "body_completeness",
        "ready_stage",
        "cache_hit",
        "result",
        "error_category",
        "network_state",
        "duration_ms",
        "app_version",
        "app_build",
        "os_version",
        "device_class",
        "environment",
        "sample_rate",
        "block_count",
        "feed_count",
        "failed_count",
        "items_added",
        "http_status",
        "image_surface",
        "avatar_source",
        "granularity",
        "sample_count"
    ]

    public struct SanitizationResult: Equatable, Sendable {
        public let sanitizedProperties: [String: ReliabilityPropertyValue]
        public let droppedKeys: [String]
        public let rejectedValueKeys: [String]
    }

    public static func sanitize(
        _ rawProperties: [String: ReliabilityPropertyValue]
    ) -> SanitizationResult {
        var clean: [String: ReliabilityPropertyValue] = [:]
        clean.reserveCapacity(rawProperties.count)
        var droppedKeys: [String] = []
        var rejectedValueKeys: [String] = []

        for key in rawProperties.keys.sorted() {
            guard allowedPropertyKeys.contains(key) else {
                droppedKeys.append(key)
                continue
            }
            guard let value = rawProperties[key] else { continue }
            switch value {
            case .string(let str):
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && isSafeStringValue(trimmed) {
                    clean[key] = .string(trimmed)
                } else {
                    rejectedValueKeys.append(key)
                }
            case .int(let num):
                clean[key] = .int(num)
            case .double(let num):
                if num.isFinite {
                    clean[key] = .double(num)
                } else {
                    rejectedValueKeys.append(key)
                }
            case .bool(let flag):
                clean[key] = .bool(flag)
            }
        }

        return SanitizationResult(
            sanitizedProperties: clean,
            droppedKeys: droppedKeys,
            rejectedValueKeys: rejectedValueKeys
        )
    }

    /// Returns `true` only when `value` contains no URLs, query strings, email addresses,
    /// auth tokens/secrets, multiline stack traces, or oversized free-form content.
    public static func isSafeStringValue(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maxSafeStringLength else {
            return false
        }
        if value.contains("\n") || value.contains("\r") {
            return false
        }
        let lower = value.lowercased()
        let forbiddenSubstrings = [
            "://",
            "http:",
            "https:",
            "mailto:",
            "bearer ",
            "sk_live_",
            "sk_test_",
            "pk_live_",
            "pk_test_",
            "eyj",
            "ghp_",
            "xoxb-",
            "aiza",
            "akia",
            "nsexception",
            "fatal error",
            "thread 0",
            "stack trace"
        ]
        for token in forbiddenSubstrings where lower.contains(token) {
            return false
        }
        // Reject query strings (`?key=val` or `&key=val`)
        if (value.contains("?") || value.contains("&")) && value.contains("=") {
            return false
        }
        // Reject email addresses via Swift 6 native Regex literal
        if value.contains(#/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/#) {
            return false
        }
        // Reject hex pointer addresses common in crash stacks (e.g. 0x0000000104a8c000)
        if value.contains(#/0x[0-9A-Fa-f]{6,}/#) {
            return false
        }
        return true
    }

    /// Sanitizes an optional MetricKit termination reason into a short, privacy-safe token
    /// with URLs, emails, paths, and memory addresses stripped.
    public static func sanitizeDiagnosticSummary(_ raw: String?, maxLength: Int = 64) -> String {
        guard let raw else { return "unknown" }
        let singleLine = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "unknown" }
        let lower = singleLine.lowercased()
        if lower.contains("watchdog") || lower.contains("0x8badf00d") {
            return "watchdog_timeout"
        }
        if lower.contains("jetsam") || lower.contains("memorystatus") || lower.contains("out of memory") {
            return "jetsam_oom"
        }
        if lower.contains("deadlock") || lower.contains("hang") {
            return "main_thread_hang"
        }
        if lower.contains("cpu") {
            return "cpu_resource_limit"
        }
        if lower.contains("disk") || lower.contains("write") {
            return "disk_write_limit"
        }
        let redacted = singleLine
            .replacing(#/https?://\S+/#, with: "[redacted_url]")
            .replacing(#/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/#, with: "[redacted_email]")
            .replacing(#/0x[0-9A-Fa-f]{4,}/#, with: "[addr]")
            .replacing(#/(?:/[A-Za-z0-9._\-]+){2,}/#, with: "[path]")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if redacted.isEmpty || !isSafeStringValue(String(redacted.prefix(maxLength))) {
            return "redacted_diagnostic"
        }
        return String(redacted.prefix(maxLength))
    }
}

// MARK: - Sink Protocol & Bounded Privacy-Safe Telemetry Emitter

public protocol ReliabilityTelemetrySink: Sendable {
    func capture(event: String, properties: [String: ReliabilityPropertyValue])
}

public struct ReliabilityTelemetryConfiguration: Equatable, Sendable {
    public var isEnabled: Bool
    public var defaultSampleRate: Double
    public var imageSampleRate: Double
    public var maxQueuedEvents: Int
    public var maxEventsPerMinute: Int
    public var maxImageEventsPerMinute: Int
    public var deliverSynchronously: Bool

    public init(
        isEnabled: Bool = true,
        defaultSampleRate: Double = 1.0,
        imageSampleRate: Double = 1.0,
        maxQueuedEvents: Int = 128,
        maxEventsPerMinute: Int = 120,
        maxImageEventsPerMinute: Int = 40,
        deliverSynchronously: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.defaultSampleRate = min(1.0, max(0.0, defaultSampleRate))
        self.imageSampleRate = min(1.0, max(0.0, imageSampleRate))
        self.maxQueuedEvents = max(1, maxQueuedEvents)
        self.maxEventsPerMinute = max(1, maxEventsPerMinute)
        self.maxImageEventsPerMinute = max(1, maxImageEventsPerMinute)
        self.deliverSynchronously = deliverSynchronously
    }
}

public struct ReliabilityTelemetryDiagnostics: Equatable, Sendable {
    public let emittedCount: Int
    public let droppedForOptOutCount: Int
    public let droppedForSamplingCount: Int
    public let droppedForDedupeCount: Int
    public let droppedForRateLimitCount: Int
    public let droppedForQueueCapCount: Int
    public let sanitizedForbiddenKeyCount: Int
    public let sanitizedForbiddenValueCount: Int
}

/// Thread-safe, bounded, consent-aware, privacy-sanitizing telemetry emitter.
/// Never blocks the main thread and guarantees zero PII/URL/body leakage.
/// Isolates high-frequency image telemetry into its own rate-limit bucket and queue priority
/// so fast scrolling can never starve or drop core reader/feed/source lifecycle events.
public final class ReliabilityTelemetryEmitter: Sendable {
    private struct QueuedEvent: Sendable {
        let name: String
        let isImageEvent: Bool
        let properties: [String: ReliabilityPropertyValue]
    }

    private struct EmitterState: Sendable {
        var config: ReliabilityTelemetryConfiguration
        var context: ReliabilityTelemetryContext
        var queue: [QueuedEvent] = []
        var isDrainScheduled = false
        var recentDedupeKeys: Set<String> = []
        var recentDedupeOrder: [String] = []
        var recentCoreEmissionInstants: [ContinuousClock.Instant] = []
        var recentImageEmissionInstants: [ContinuousClock.Instant] = []
        var emittedCount = 0
        var droppedForOptOutCount = 0
        var droppedForSamplingCount = 0
        var droppedForDedupeCount = 0
        var droppedForRateLimitCount = 0
        var droppedForQueueCapCount = 0
        var sanitizedForbiddenKeyCount = 0
        var sanitizedForbiddenValueCount = 0
    }

    private static let maxDedupeKeys = 256
    private let sink: any ReliabilityTelemetrySink
    private let stateLock: OSAllocatedUnfairLock<EmitterState>

    public init(
        sink: any ReliabilityTelemetrySink,
        context: ReliabilityTelemetryContext = .fallback,
        configuration: ReliabilityTelemetryConfiguration = ReliabilityTelemetryConfiguration()
    ) {
        self.sink = sink
        self.stateLock = OSAllocatedUnfairLock(
            initialState: EmitterState(config: configuration, context: context)
        )
    }

    public func setEnabled(_ enabled: Bool) {
        stateLock.withLock { state in
            state.config.isEnabled = enabled
            if !enabled {
                state.queue.removeAll(keepingCapacity: false)
            }
        }
    }

    public func updateContext(_ context: ReliabilityTelemetryContext) {
        stateLock.withLock { state in
            state.context = context
        }
    }

    /// Clears queued events and deduplication memory (e.g. on user sign-out or account deletion).
    public func reset() {
        stateLock.withLock { state in
            state.queue.removeAll(keepingCapacity: false)
            state.recentDedupeKeys.removeAll(keepingCapacity: false)
            state.recentDedupeOrder.removeAll(keepingCapacity: false)
            state.recentCoreEmissionInstants.removeAll(keepingCapacity: false)
            state.recentImageEmissionInstants.removeAll(keepingCapacity: false)
        }
    }

    public func diagnosticsSnapshot() -> ReliabilityTelemetryDiagnostics {
        stateLock.withLock { state in
            ReliabilityTelemetryDiagnostics(
                emittedCount: state.emittedCount,
                droppedForOptOutCount: state.droppedForOptOutCount,
                droppedForSamplingCount: state.droppedForSamplingCount,
                droppedForDedupeCount: state.droppedForDedupeCount,
                droppedForRateLimitCount: state.droppedForRateLimitCount,
                droppedForQueueCapCount: state.droppedForQueueCapCount,
                sanitizedForbiddenKeyCount: state.sanitizedForbiddenKeyCount,
                sanitizedForbiddenValueCount: state.sanitizedForbiddenValueCount
            )
        }
    }

    /// Synchronously drains all pending events to the configured sink (primarily for tests & clean shutdown).
    public func flushSync() {
        drainQueue()
    }

    private static func isImageLifecycleEvent(_ event: ReliabilityTelemetryEventName) -> Bool {
        event == .articleImageLoadCompleted || event == .articleImageLoadFailed
    }

    /// Generic privacy-sanitized capture entry point.
    /// Any forbidden key or unsafe string value (URL/email/token/stack trace) is stripped before dispatch.
    @discardableResult
    public func capture(
        _ event: ReliabilityTelemetryEventName,
        operationID: String? = nil,
        dedupeKeyOverride: String? = nil,
        properties rawProperties: [String: ReliabilityPropertyValue],
        sampleRateOverride: Double? = nil,
        now: ContinuousClock.Instant = ContinuousClock.now
    ) -> Bool {
        enum DispatchDecision {
            case dropped
            case deliverSync
            case scheduleAsync
            case enqueuedOnly
        }

        let isImageEvent = Self.isImageLifecycleEvent(event)
        let decision: DispatchDecision = stateLock.withLock { state in
            guard state.config.isEnabled else {
                state.droppedForOptOutCount += 1
                return .dropped
            }

            let effectiveRate = min(
                1.0,
                max(0.0, sampleRateOverride ?? defaultSampleRate(for: event, config: state.config))
            )
            let samplingSeed = operationID ?? UUID().uuidString.lowercased()
            guard Self.shouldSample(seed: samplingSeed, rate: effectiveRate) else {
                state.droppedForSamplingCount += 1
                return .dropped
            }

            let effectiveDedupeKey: String? = {
                if let dedupeKeyOverride, !dedupeKeyOverride.isEmpty {
                    return dedupeKeyOverride
                }
                if let operationID, !operationID.isEmpty {
                    return "\(event.rawValue)|\(operationID)"
                }
                return nil
            }()

            if let dedupeKey = effectiveDedupeKey {
                if state.recentDedupeKeys.contains(dedupeKey) {
                    state.droppedForDedupeCount += 1
                    return .dropped
                }
                state.recentDedupeKeys.insert(dedupeKey)
                state.recentDedupeOrder.append(dedupeKey)
                while state.recentDedupeOrder.count > Self.maxDedupeKeys {
                    let evicted = state.recentDedupeOrder.removeFirst()
                    state.recentDedupeKeys.remove(evicted)
                }
            }

            // Sliding 60-second monotonic rate cap — isolated buckets for image vs core events
            // so fast-scroll image bursts can never starve reader_open / failure / source_add events.
            if isImageEvent {
                state.recentImageEmissionInstants.removeAll { instant in
                    instant.duration(to: now) >= .seconds(60)
                }
                guard state.recentImageEmissionInstants.count < state.config.maxImageEventsPerMinute else {
                    state.droppedForRateLimitCount += 1
                    return .dropped
                }
            } else {
                state.recentCoreEmissionInstants.removeAll { instant in
                    instant.duration(to: now) >= .seconds(60)
                }
                guard state.recentCoreEmissionInstants.count < state.config.maxEventsPerMinute else {
                    state.droppedForRateLimitCount += 1
                    return .dropped
                }
            }

            var merged = rawProperties
            merged["schema_version"] = .string(state.context.schemaVersion)
            merged["app_version"] = .string(state.context.appVersion)
            merged["app_build"] = .string(state.context.appBuild)
            merged["os_version"] = .string(state.context.osVersion)
            merged["device_class"] = .string(state.context.deviceClass.rawValue)
            merged["environment"] = .string(state.context.environment)
            merged["sample_rate"] = .double(effectiveRate)
            if let operationID, !operationID.isEmpty {
                merged["operation_id"] = .string(operationID)
            }

            let sanitization = ReliabilityPrivacySanitizer.sanitize(merged)
            state.sanitizedForbiddenKeyCount += sanitization.droppedKeys.count
            state.sanitizedForbiddenValueCount += sanitization.rejectedValueKeys.count

            if state.queue.count >= state.config.maxQueuedEvents {
                if isImageEvent {
                    // Never allow image bursts to evict queued core lifecycle events.
                    state.droppedForQueueCapCount += 1
                    return .dropped
                }
                if let oldestImageIdx = state.queue.firstIndex(where: \.isImageEvent) {
                    state.queue.remove(at: oldestImageIdx)
                } else {
                    state.queue.removeFirst()
                }
                state.droppedForQueueCapCount += 1
            }

            state.queue.append(
                QueuedEvent(
                    name: event.rawValue,
                    isImageEvent: isImageEvent,
                    properties: sanitization.sanitizedProperties
                )
            )
            if isImageEvent {
                state.recentImageEmissionInstants.append(now)
            } else {
                state.recentCoreEmissionInstants.append(now)
            }
            state.emittedCount += 1

            if state.config.deliverSynchronously {
                return .deliverSync
            }
            if !state.isDrainScheduled {
                state.isDrainScheduled = true
                return .scheduleAsync
            }
            return .enqueuedOnly
        }

        switch decision {
        case .dropped:
            return false
        case .deliverSync:
            drainQueue()
            return true
        case .scheduleAsync:
            Task(priority: .utility) { [weak self] in
                self?.drainQueue()
            }
            return true
        case .enqueuedOnly:
            return true
        }
    }

    // MARK: - Typed Event Recording APIs

    @discardableResult
    public func recordReaderOpen(
        operationID: String,
        sourceType: ReliabilitySourceType,
        cacheHit: ReliabilityCacheHit,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .readerOpen,
            operationID: operationID,
            properties: [
                "source_type": .string(sourceType.rawValue),
                "cache_hit": .string(cacheHit.rawValue),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    @discardableResult
    public func recordReaderContentReady(
        operationID: String,
        sourceType: ReliabilitySourceType,
        bodyCompleteness: ReliabilityBodyCompleteness,
        readyStage: ReliabilityReadyStage,
        cacheHit: ReliabilityCacheHit,
        durationMS: Int,
        blockCount: Int,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .readerContentReady,
            operationID: operationID,
            dedupeKeyOverride: "\(ReliabilityTelemetryEventName.readerContentReady.rawValue)|\(operationID)|\(readyStage.rawValue)",
            properties: [
                "source_type": .string(sourceType.rawValue),
                "body_completeness": .string(bodyCompleteness.rawValue),
                "ready_stage": .string(readyStage.rawValue),
                "cache_hit": .string(cacheHit.rawValue),
                "result": .string(bodyCompleteness == .full ? ReliabilityResult.success.rawValue : ReliabilityResult.partial.rawValue),
                "duration_ms": .int(max(0, durationMS)),
                "block_count": .int(max(0, blockCount)),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    @discardableResult
    public func recordReaderLoadFailed(
        operationID: String,
        sourceType: ReliabilitySourceType,
        bodyCompleteness: ReliabilityBodyCompleteness,
        errorCategory: ReliabilityErrorCategory,
        durationMS: Int,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .readerLoadFailed,
            operationID: operationID,
            properties: [
                "source_type": .string(sourceType.rawValue),
                "body_completeness": .string(bodyCompleteness.rawValue),
                "result": .string(ReliabilityResult.failure.rawValue),
                "error_category": .string(errorCategory.rawValue),
                "duration_ms": .int(max(0, durationMS)),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    @discardableResult
    public func recordReaderOpenCancelled(
        operationID: String,
        sourceType: ReliabilitySourceType,
        durationMS: Int,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .readerOpenCancelled,
            operationID: operationID,
            properties: [
                "source_type": .string(sourceType.rawValue),
                "result": .string(ReliabilityResult.cancelled.rawValue),
                "error_category": .string(ReliabilityErrorCategory.cancelled.rawValue),
                "duration_ms": .int(max(0, durationMS)),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    @discardableResult
    public func recordFeedRefreshCompleted(
        operationID: String,
        sourceType: ReliabilitySourceType = .rss,
        result: ReliabilityResult,
        errorCategory: ReliabilityErrorCategory = .none,
        durationMS: Int,
        feedCount: Int,
        failedCount: Int,
        itemsAdded: Int,
        cacheHit: ReliabilityCacheHit = .network,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .feedRefreshCompleted,
            operationID: operationID,
            properties: [
                "source_type": .string(sourceType.rawValue),
                "result": .string(result.rawValue),
                "error_category": .string(errorCategory.rawValue),
                "duration_ms": .int(max(0, durationMS)),
                "feed_count": .int(max(0, feedCount)),
                "failed_count": .int(max(0, failedCount)),
                "items_added": .int(max(0, itemsAdded)),
                "cache_hit": .string(cacheHit.rawValue),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    /// Records a denominator-consistent article/card image load outcome.
    /// Both `article_image_load_completed` (denominator) and `article_image_load_failed` (numerator on failure)
    /// share the exact same `operation_id` and deterministic sampling decision so failure rate is unbiased.
    @discardableResult
    public func recordArticleImageLoad(
        operationID: String,
        surface: ReliabilityImageSurface,
        result: ReliabilityResult,
        cacheHit: ReliabilityCacheHit,
        errorCategory: ReliabilityErrorCategory = .none,
        durationMS: Int,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        let baseProps: [String: ReliabilityPropertyValue] = [
            "image_surface": .string(surface.rawValue),
            "result": .string(result.rawValue),
            "cache_hit": .string(cacheHit.rawValue),
            "error_category": .string(errorCategory.rawValue),
            "duration_ms": .int(max(0, durationMS)),
            "network_state": .string(networkState.rawValue)
        ]
        let completedEmitted = capture(
            .articleImageLoadCompleted,
            operationID: operationID,
            properties: baseProps
        )
        if result == .failure {
            _ = capture(
                .articleImageLoadFailed,
                operationID: operationID,
                properties: baseProps
            )
        }
        return completedEmitted
    }

    @discardableResult
    public func recordSourceAddStarted(
        operationID: String,
        sourceType: ReliabilitySourceType,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .sourceAddStarted,
            operationID: operationID,
            properties: [
                "source_type": .string(sourceType.rawValue),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    @discardableResult
    public func recordSourceAddCompleted(
        operationID: String,
        sourceType: ReliabilitySourceType,
        durationMS: Int,
        itemsAdded: Int,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .sourceAddCompleted,
            operationID: operationID,
            properties: [
                "source_type": .string(sourceType.rawValue),
                "result": .string(ReliabilityResult.success.rawValue),
                "duration_ms": .int(max(0, durationMS)),
                "items_added": .int(max(0, itemsAdded)),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    @discardableResult
    public func recordSourceAddFailed(
        operationID: String,
        sourceType: ReliabilitySourceType,
        errorCategory: ReliabilityErrorCategory,
        durationMS: Int,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .sourceAddFailed,
            operationID: operationID,
            properties: [
                "source_type": .string(sourceType.rawValue),
                "result": .string(ReliabilityResult.failure.rawValue),
                "error_category": .string(errorCategory.rawValue),
                "duration_ms": .int(max(0, durationMS)),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    @discardableResult
    public func recordAuthorAvatarResolved(
        operationID: String,
        resolutionSource: ReliabilityAvatarResolutionSource,
        result: ReliabilityResult,
        cacheHit: ReliabilityCacheHit,
        durationMS: Int,
        networkState: ReliabilityNetworkState
    ) -> Bool {
        capture(
            .authorAvatarResolved,
            operationID: operationID,
            properties: [
                "avatar_source": .string(resolutionSource.rawValue),
                "result": .string(result.rawValue),
                "cache_hit": .string(cacheHit.rawValue),
                "duration_ms": .int(max(0, durationMS)),
                "network_state": .string(networkState.rawValue)
            ]
        )
    }

    // MARK: - Internal Drain & Deterministic Sampling

    private func defaultSampleRate(
        for event: ReliabilityTelemetryEventName,
        config: ReliabilityTelemetryConfiguration
    ) -> Double {
        switch event {
        case .articleImageLoadCompleted, .articleImageLoadFailed:
            return config.imageSampleRate
        default:
            return config.defaultSampleRate
        }
    }

    /// Deterministic FNV-1a 64-bit hash sampler so paired numerator/denominator events sharing an
    /// `operation_id` always receive the exact same sampling decision.
    internal static func shouldSample(seed: String, rate: Double) -> Bool {
        if rate >= 1.0 { return true }
        if rate <= 0.0 { return false }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let unitBucket = Double(hash % 10_000) / 10_000.0
        return unitBucket < rate
    }

    private func drainQueue() {
        while true {
            let batch: [QueuedEvent] = stateLock.withLock { state in
                if state.queue.isEmpty {
                    state.isDrainScheduled = false
                    return []
                }
                let drained = state.queue
                state.queue.removeAll(keepingCapacity: true)
                return drained
            }
            if batch.isEmpty {
                return
            }
            for item in batch {
                sink.capture(event: item.name, properties: item.properties)
            }
        }
    }
}

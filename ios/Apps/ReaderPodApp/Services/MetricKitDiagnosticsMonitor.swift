import Foundation
import os
import OSLog
import ReaderPodCore
#if canImport(MetricKit)
import MetricKit
#endif
#if DEBUG && canImport(UIKit)
import UIKit
#endif

/// Apple + X-style out-of-process crash, hang, CPU/disk exception, and launch/hitch/memory
/// diagnostics monitor backed by `MetricKit`.
///
/// Subscribes once at app startup via `MXMetricManagerSubscriber` (iOS 18+ baseline; iOS 27
/// async MetricManager APIs will be evaluated behind `#available(iOS 27.0, *)` once SDK stabilizes),
/// writes structured `OSLog` entries, and forwards privacy-sanitized daily aggregate payloads
/// to PostHog via `LiveServicesManager.track(_:properties:)`.
///
/// Privacy boundary: ZERO article bodies, titles, URLs, emails, audio payloads, tokens, or raw
/// call-stack symbols are ever forwarded.
public final class MetricKitDiagnosticsMonitor: NSObject, @unchecked Sendable {
    public static let shared = MetricKitDiagnosticsMonitor()

    private static let logger = Logger(
        subsystem: "app.readerpod.ios",
        category: "MetricKit"
    )

    /// Scroll hitch time ratio thresholds (ms of hitch per second of scrolling per Apple definition).
    private static let scrollHitchGreenCeilingMSPerSec: Double = 5.0
    private static let scrollHitchFailThresholdMSPerSec: Double = 10.0

    private let stateLock = OSAllocatedUnfairLock()
    private var isStarted = false

    private override init() {
        super.init()
    }

    /// Registers this monitor with `MXMetricManager.shared` once per process lifetime
    /// and starts the DEBUG-only main-thread hitch watchdog.
    public func start() {
        stateLock.lock()
        guard !isStarted else {
            stateLock.unlock()
            return
        }
        isStarted = true
        stateLock.unlock()

        #if canImport(MetricKit)
        MXMetricManager.shared.add(self)
        Self.logger.info("MetricKitDiagnosticsMonitor registered with MXMetricManager.")
        #endif

        #if DEBUG
        MainThreadHitchWatchdog.shared.start()
        #endif
    }

    private func forwardToPostHog(event: String, properties: [String: String]) {
        Task { @MainActor in
            var payload: [String: Any] = [:]
            payload.reserveCapacity(properties.count)
            for (key, value) in properties {
                payload[key] = value
            }
            LiveServicesManager.track(event, properties: payload)
        }
    }
}

#if canImport(MetricKit)
extension MetricKitDiagnosticsMonitor: MXMetricManagerSubscriber {
    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            processCrashDiagnostics(payload.crashDiagnostics ?? [])
            processHangDiagnostics(payload.hangDiagnostics ?? [])
            processCPUExceptionDiagnostics(payload.cpuExceptionDiagnostics ?? [])
            processDiskWriteExceptionDiagnostics(payload.diskWriteExceptionDiagnostics ?? [])
        }
    }

    public func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            let meta = payload.metaData
            let deviceType = meta?.deviceType ?? "unknown"
            let windowSeconds = max(0, Int(payload.timeStampEnd.timeIntervalSince(payload.timeStampBegin).rounded()))
            var properties: [String: String] = [
                "granularity": "daily_device_aggregate",
                "app_version": payload.latestApplicationVersion,
                "app_build": meta?.applicationBuildVersion ?? "unknown",
                "os_version": meta?.osVersion ?? "unknown",
                "device_type": deviceType,
                "device_class": inferDeviceClass(from: deviceType),
                "payload_window_seconds": String(windowSeconds)
            ]

            var missingSections: [String] = []
            var totalSampleCount = 0

            if let launchMetrics = payload.applicationLaunchMetrics {
                let firstDraw = averageDurationMillisecondsAndSamples(
                    from: launchMetrics.histogrammedTimeToFirstDraw
                )
                if let firstDrawMS = firstDraw.averageMS {
                    properties["launch_time_to_first_draw_ms"] = formatMetric(firstDrawMS)
                }
                properties["launch_sample_count"] = String(firstDraw.sampleCount)
                totalSampleCount += firstDraw.sampleCount

                if let resumeMS = averageDurationMillisecondsAndSamples(
                    from: launchMetrics.histogrammedApplicationResumeTime
                ).averageMS {
                    properties["launch_resume_time_ms"] = formatMetric(resumeMS)
                }
                if let optimizedFirstDrawMS = averageDurationMillisecondsAndSamples(
                    from: launchMetrics.histogrammedOptimizedTimeToFirstDraw
                ).averageMS {
                    properties["launch_optimized_first_draw_ms"] = formatMetric(optimizedFirstDrawMS)
                }
            } else {
                missingSections.append("launch")
            }

            if let responsivenessMetrics = payload.applicationResponsivenessMetrics {
                let hangStats = averageDurationMillisecondsAndSamples(
                    from: responsivenessMetrics.histogrammedApplicationHangTime
                )
                if let avgHangMS = hangStats.averageMS {
                    properties["responsiveness_hang_time_ms"] = formatMetric(avgHangMS)
                }
                properties["responsiveness_sample_count"] = String(hangStats.sampleCount)
                totalSampleCount += hangStats.sampleCount
            } else {
                missingSections.append("responsiveness")
            }

            if let animationMetrics = payload.animationMetrics {
                let hitchMeasurement = animationMetrics.scrollHitchTimeRatio
                let hitchRatio = hitchMeasurement.value
                let hitchUnit = hitchMeasurement.unit.symbol
                let formattedHitch = formatMetric(hitchRatio)
                let budgetStatus = scrollHitchBudgetStatus(for: hitchRatio)

                properties["scroll_hitch_time_ratio"] = formattedHitch
                properties["scroll_hitch_time_ratio_unit"] = hitchUnit
                properties["scroll_hitch_budget_status"] = budgetStatus

                processScrollHitchMetric(
                    hitchRatio: hitchRatio,
                    formattedRatio: formattedHitch,
                    unitSymbol: hitchUnit,
                    budgetStatus: budgetStatus,
                    payload: payload
                )
            } else {
                missingSections.append("animation")
            }

            if let memoryMetrics = payload.memoryMetrics {
                let peakMB = memoryMetrics.peakMemoryUsage.converted(to: .megabytes).value
                properties["peak_memory_mb"] = formatMetric(peakMB)
                let avgSuspendedMB = memoryMetrics.averageSuspendedMemory.averageMeasurement
                    .converted(to: .megabytes).value
                properties["avg_suspended_memory_mb"] = formatMetric(avgSuspendedMB)
            } else {
                missingSections.append("memory")
            }

            if let cpuMetrics = payload.cpuMetrics {
                let cpuMS = cpuMetrics.cumulativeCPUTime.converted(to: .milliseconds).value
                properties["cumulative_cpu_time_ms"] = formatMetric(cpuMS)
            } else {
                missingSections.append("cpu")
            }

            if let diskMetrics = payload.diskIOMetrics {
                let diskMB = diskMetrics.cumulativeLogicalWrites.converted(to: .megabytes).value
                properties["cumulative_disk_writes_mb"] = formatMetric(diskMB)
            } else {
                missingSections.append("disk_io")
            }

            properties["sample_count"] = String(totalSampleCount)
            properties["missing_sections"] = missingSections.isEmpty ? "none" : missingSections.joined(separator: ",")

            Self.logger.info(
                "MetricKit metrics received: version=\(payload.latestApplicationVersion, privacy: .public) build=\(properties["app_build"] ?? "unknown", privacy: .public) samples=\(totalSampleCount) peak_mb=\(properties["peak_memory_mb"] ?? "n/a", privacy: .public) hitch=\(properties["scroll_hitch_time_ratio"] ?? "n/a", privacy: .public) hitch_status=\(properties["scroll_hitch_budget_status"] ?? "n/a", privacy: .public) hang_ms=\(properties["responsiveness_hang_time_ms"] ?? "n/a", privacy: .public) missing=\(properties["missing_sections"] ?? "none", privacy: .public)"
            )
            forwardToPostHog(event: "ios_metrickit_metrics", properties: properties)
        }
    }

    // MARK: - Animation Hitch Metric Processor

    private func scrollHitchBudgetStatus(for hitchRatioMSPerSec: Double) -> String {
        if hitchRatioMSPerSec < Self.scrollHitchGreenCeilingMSPerSec {
            return "green"
        }
        if hitchRatioMSPerSec < Self.scrollHitchFailThresholdMSPerSec {
            return "warning"
        }
        return "exceeded"
    }

    private func processScrollHitchMetric(
        hitchRatio: Double,
        formattedRatio: String,
        unitSymbol: String,
        budgetStatus: String,
        payload: MXMetricPayload
    ) {
        let appVersion = payload.latestApplicationVersion
        let appBuild = payload.metaData?.applicationBuildVersion ?? "unknown"
        let osVersion = payload.metaData?.osVersion ?? "unknown"
        let deviceType = payload.metaData?.deviceType ?? "unknown"

        if hitchRatio >= Self.scrollHitchFailThresholdMSPerSec {
            Self.logger.warning(
                "MetricKit scroll hitch budget exceeded: scroll_hitch_time_ratio=\(formattedRatio, privacy: .public) unit=\(unitSymbol, privacy: .public) status=\(budgetStatus, privacy: .public) version=\(appVersion, privacy: .public) build=\(appBuild, privacy: .public) os=\(osVersion, privacy: .public) device=\(deviceType, privacy: .public)"
            )
            let diagnosticProperties: [String: String] = [
                "granularity": "daily_device_aggregate",
                "diagnostic_kind": "scroll_hitch_regression",
                "scroll_hitch_time_ratio": formattedRatio,
                "scroll_hitch_time_ratio_unit": unitSymbol,
                "scroll_hitch_budget_status": budgetStatus,
                "app_version": appVersion,
                "app_build": appBuild,
                "os_version": osVersion,
                "device_type": deviceType,
                "device_class": inferDeviceClass(from: deviceType),
                "sample_count": "1"
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: diagnosticProperties)
        } else {
            Self.logger.info(
                "MetricKit scroll hitch metric: scroll_hitch_time_ratio=\(formattedRatio, privacy: .public) unit=\(unitSymbol, privacy: .public) status=\(budgetStatus, privacy: .public) version=\(appVersion, privacy: .public)"
            )
        }
    }

    // MARK: - Diagnostic Payload Processors

    private func processCrashDiagnostics(_ diagnostics: [MXCrashDiagnostic]) {
        let batchCount = String(diagnostics.count)
        for diagnostic in diagnostics {
            let signalValue = diagnostic.signal.map { String($0.intValue) } ?? "unknown"
            let exceptionValue = diagnostic.exceptionType.map { String($0.intValue) } ?? "unknown"
            let termination = ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(diagnostic.terminationReason)
            let appVersion = diagnostic.applicationVersion
            let appBuild = diagnostic.metaData.applicationBuildVersion
            let osVersion = diagnostic.metaData.osVersion
            let deviceType = diagnostic.metaData.deviceType

            Self.logger.error(
                "MetricKit crash diagnostic: signal=\(signalValue, privacy: .public) exception=\(exceptionValue, privacy: .public) version=\(appVersion, privacy: .public) build=\(appBuild, privacy: .public) os=\(osVersion, privacy: .public)"
            )

            let properties: [String: String] = [
                "granularity": "daily_device_aggregate",
                "diagnostic_kind": "crash",
                "signal": signalValue,
                "exception_type": exceptionValue,
                "termination_reason": termination,
                "app_version": appVersion,
                "app_build": appBuild,
                "os_version": osVersion,
                "device_type": deviceType,
                "device_class": inferDeviceClass(from: deviceType),
                "sample_count": batchCount
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    private func processHangDiagnostics(_ diagnostics: [MXHangDiagnostic]) {
        let batchCount = String(diagnostics.count)
        for diagnostic in diagnostics {
            let durationMS = diagnostic.hangDuration.converted(to: .milliseconds).value
            let formattedMS = formatMetric(durationMS)
            let appVersion = diagnostic.applicationVersion
            let appBuild = diagnostic.metaData.applicationBuildVersion
            let osVersion = diagnostic.metaData.osVersion
            let deviceType = diagnostic.metaData.deviceType

            Self.logger.warning(
                "MetricKit hang diagnostic: hang_duration_ms=\(formattedMS, privacy: .public) version=\(appVersion, privacy: .public) build=\(appBuild, privacy: .public) os=\(osVersion, privacy: .public)"
            )

            let properties: [String: String] = [
                "granularity": "daily_device_aggregate",
                "diagnostic_kind": "hang",
                "hang_duration_ms": formattedMS,
                "app_version": appVersion,
                "app_build": appBuild,
                "os_version": osVersion,
                "device_type": deviceType,
                "device_class": inferDeviceClass(from: deviceType),
                "sample_count": batchCount
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    private func processCPUExceptionDiagnostics(_ diagnostics: [MXCPUExceptionDiagnostic]) {
        let batchCount = String(diagnostics.count)
        for diagnostic in diagnostics {
            let cpuTimeMS = diagnostic.totalCPUTime.converted(to: .milliseconds).value
            let sampledTimeMS = diagnostic.totalSampledTime.converted(to: .milliseconds).value
            let appVersion = diagnostic.applicationVersion
            let appBuild = diagnostic.metaData.applicationBuildVersion
            let osVersion = diagnostic.metaData.osVersion
            let deviceType = diagnostic.metaData.deviceType

            Self.logger.warning(
                "MetricKit CPU exception: cpu_ms=\(self.formatMetric(cpuTimeMS), privacy: .public) sampled_ms=\(self.formatMetric(sampledTimeMS), privacy: .public) version=\(appVersion, privacy: .public) build=\(appBuild, privacy: .public)"
            )

            let properties: [String: String] = [
                "granularity": "daily_device_aggregate",
                "diagnostic_kind": "cpu_exception",
                "cpu_time_ms": formatMetric(cpuTimeMS),
                "sampled_time_ms": formatMetric(sampledTimeMS),
                "app_version": appVersion,
                "app_build": appBuild,
                "os_version": osVersion,
                "device_type": deviceType,
                "device_class": inferDeviceClass(from: deviceType),
                "sample_count": batchCount
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    private func processDiskWriteExceptionDiagnostics(
        _ diagnostics: [MXDiskWriteExceptionDiagnostic]
    ) {
        let batchCount = String(diagnostics.count)
        for diagnostic in diagnostics {
            let writesMB = diagnostic.totalWritesCaused.converted(to: .megabytes).value
            let appVersion = diagnostic.applicationVersion
            let appBuild = diagnostic.metaData.applicationBuildVersion
            let osVersion = diagnostic.metaData.osVersion
            let deviceType = diagnostic.metaData.deviceType

            Self.logger.warning(
                "MetricKit disk write exception: writes_mb=\(self.formatMetric(writesMB), privacy: .public) version=\(appVersion, privacy: .public) build=\(appBuild, privacy: .public)"
            )

            let properties: [String: String] = [
                "granularity": "daily_device_aggregate",
                "diagnostic_kind": "disk_write_exception",
                "disk_writes_mb": formatMetric(writesMB),
                "app_version": appVersion,
                "app_build": appBuild,
                "os_version": osVersion,
                "device_type": deviceType,
                "device_class": inferDeviceClass(from: deviceType),
                "sample_count": batchCount
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    // MARK: - Helpers

    private func averageDurationMillisecondsAndSamples(
        from histogram: MXHistogram<UnitDuration>
    ) -> (averageMS: Double?, sampleCount: Int) {
        var weightedSum: Double = 0
        var totalCount = 0
        let enumerator = histogram.bucketEnumerator
        while let bucket = enumerator.nextObject() as? MXHistogramBucket<UnitDuration> {
            let startMS = bucket.bucketStart.converted(to: .milliseconds).value
            let endMS = bucket.bucketEnd.converted(to: .milliseconds).value
            let midpointMS = (startMS + endMS) / 2.0
            let count = bucket.bucketCount
            weightedSum += midpointMS * Double(count)
            totalCount += count
        }
        guard totalCount > 0 else { return (nil, 0) }
        return (weightedSum / Double(totalCount), totalCount)
    }

    private func inferDeviceClass(from deviceType: String) -> String {
        let lower = deviceType.lowercased()
        if lower.contains("ipad") { return ReliabilityDeviceClass.ipad.rawValue }
        if lower.contains("iphone") { return ReliabilityDeviceClass.iphone.rawValue }
        if lower.contains("mac") { return ReliabilityDeviceClass.mac.rawValue }
        if lower.contains("sim") { return ReliabilityDeviceClass.simulator.rawValue }
        return ReliabilityDeviceClass.unknown.rawValue
    }

    private func formatMetric(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}
#endif

#if DEBUG
/// Lightweight DEBUG-only main-thread hitch & responsiveness watchdog.
///
/// Runs a 50 ms `.utility`-QoS `DispatchSourceTimer` on a dedicated private background queue
/// and pings the MainActor with a monotonic `ContinuousClock` timestamp. If the main thread
/// fails to respond within `100 ms` while foregrounded, emits a throttled (<= 1 per 2 s)
/// structured `os.Logger` warning/fault and an `OSSignposter` `MainThreadHitch` event.
///
/// Automatically pauses on `UIApplication.didEnterBackgroundNotification` and resumes on
/// `UIApplication.willEnterForegroundNotification` so iOS process suspension never emits
/// false-positive hitch logs. Compiled out completely in Release builds.
public final class MainThreadHitchWatchdog: Sendable {
    public static let shared = MainThreadHitchWatchdog()

    private static let logger = Logger(
        subsystem: "app.readerpod.ios",
        category: "MainThreadHitchWatchdog"
    )
    private static let signposter = OSSignposter(logger: logger)

    private static let pingInterval: DispatchTimeInterval = .milliseconds(50)
    private static let hitchThreshold: Duration = .milliseconds(100)
    private static let hangFaultThresholdMS: Double = 250.0
    private static let reportThrottleInterval: Duration = .seconds(2)

    private struct WatchdogState: Sendable {
        var isStarted = false
        var isPausedForBackground = false
        var pingGeneration: UInt64 = 0
        var pendingPingStart: ContinuousClock.Instant? = nil
        var pendingPingGeneration: UInt64 = 0
        var lastReportedAt: ContinuousClock.Instant? = nil
    }

    // unchecked-sendable-justification: Stored and mutated exclusively inside MainThreadHitchWatchdog.resources OSAllocatedUnfairLock.
    private struct ResourceState: @unchecked Sendable {
        var timer: DispatchSourceTimer? = nil
        var isTimerSuspended = false
        var notificationTokens: [any NSObjectProtocol] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: WatchdogState())
    private let resources = OSAllocatedUnfairLock(initialState: ResourceState())
    private let watchdogQueue = DispatchQueue(
        label: "app.readerpod.ios.hitch-watchdog",
        qos: .utility
    )
    private let clock = ContinuousClock()

    private init() {}

    deinit {
        stop()
    }

    /// Starts the DEBUG main-thread watchdog once per process lifetime.
    public func start() {
        let shouldStart = state.withLock { s -> Bool in
            guard !s.isStarted else { return false }
            s.isStarted = true
            s.isPausedForBackground = false
            s.pendingPingStart = nil
            s.pingGeneration &+= 1
            return true
        }
        guard shouldStart else { return }

        let timer = DispatchSource.makeTimerSource(flags: [], queue: watchdogQueue)
        timer.schedule(
            deadline: .now() + Self.pingInterval,
            repeating: Self.pingInterval,
            leeway: .milliseconds(10)
        )
        timer.setEventHandler { [weak self] in
            self?.handleTimerTick()
        }

        let tokens: [any NSObjectProtocol]
        #if canImport(UIKit)
        let center = NotificationCenter.default
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.pauseForBackground()
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.resumeForForeground()
        }
        tokens = [bgToken, fgToken]
        #else
        tokens = []
        #endif

        resources.withLockUnchecked { res in
            res.timer = timer
            res.isTimerSuspended = false
            res.notificationTokens = tokens
        }
        timer.resume()

        Self.logger.info("MainThreadHitchWatchdog started (interval=50ms threshold=100ms throttle=2s).")
    }

    /// Stops the watchdog and releases timer and lifecycle notification observers.
    public func stop() {
        let wasStarted = state.withLock { s -> Bool in
            guard s.isStarted else { return false }
            s.isStarted = false
            s.isPausedForBackground = false
            s.pendingPingStart = nil
            s.pingGeneration &+= 1
            return true
        }
        guard wasStarted else { return }

        let removedTokens: [any NSObjectProtocol] = resources.withLockUnchecked { res in
            if let timer = res.timer {
                if res.isTimerSuspended {
                    timer.resume()
                    res.isTimerSuspended = false
                }
                timer.setEventHandler {}
                timer.cancel()
                res.timer = nil
            }
            let tokens = res.notificationTokens
            res.notificationTokens.removeAll(keepingCapacity: false)
            return tokens
        }
        for token in removedTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Lifecycle Pause / Resume

    private func pauseForBackground() {
        state.withLock { s in
            guard s.isStarted else { return }
            s.isPausedForBackground = true
            s.pendingPingStart = nil
            s.pingGeneration &+= 1
        }
        resources.withLock { res in
            if let timer = res.timer, !res.isTimerSuspended {
                timer.suspend()
                res.isTimerSuspended = true
            }
        }
    }

    private func resumeForForeground() {
        state.withLock { s in
            guard s.isStarted else { return }
            s.pendingPingStart = nil
            s.pingGeneration &+= 1
            s.isPausedForBackground = false
        }
        resources.withLock { res in
            if let timer = res.timer, res.isTimerSuspended {
                timer.resume()
                res.isTimerSuspended = false
            }
        }
    }

    // MARK: - Watchdog Ping / Pong

    private func handleTimerTick() {
        let now = clock.now
        enum TickAction: Sendable {
            case ignore
            case sendPing(generation: UInt64)
            case reportOngoingStall(durationMS: Double)
        }

        let action = state.withLock { s -> TickAction in
            guard s.isStarted, !s.isPausedForBackground else {
                return .ignore
            }
            if let pendingStart = s.pendingPingStart {
                let elapsed = pendingStart.duration(to: now)
                if elapsed > Self.hitchThreshold,
                   Self.shouldReport(now: now, lastReportedAt: s.lastReportedAt) {
                    s.lastReportedAt = now
                    return .reportOngoingStall(durationMS: Self.milliseconds(from: elapsed))
                }
                return .ignore
            }

            s.pingGeneration &+= 1
            let generation = s.pingGeneration
            s.pendingPingStart = now
            s.pendingPingGeneration = generation
            return .sendPing(generation: generation)
        }

        switch action {
        case .ignore:
            break
        case .reportOngoingStall(let durationMS):
            emitHitchAlert(durationMS: durationMS, source: "watchdog_timer")
        case .sendPing(let generation):
            Task(priority: .high) { @MainActor [weak self] in
                self?.handleMainThreadPong(generation: generation)
            }
        }
    }

    @MainActor
    private func handleMainThreadPong(generation: UInt64) {
        let now = clock.now
        let stallDurationMS = state.withLock { s -> Double? in
            guard s.isStarted,
                  !s.isPausedForBackground,
                  s.pendingPingGeneration == generation,
                  let pendingStart = s.pendingPingStart else {
                return nil
            }
            s.pendingPingStart = nil

            let elapsed = pendingStart.duration(to: now)
            guard elapsed > Self.hitchThreshold,
                  Self.shouldReport(now: now, lastReportedAt: s.lastReportedAt) else {
                return nil
            }
            s.lastReportedAt = now
            return Self.milliseconds(from: elapsed)
        }

        if let stallDurationMS {
            emitHitchAlert(durationMS: stallDurationMS, source: "main_thread_pong")
        }
    }

    private func emitHitchAlert(durationMS: Double, source: String) {
        let formattedMS = String(format: "%.1f", durationMS)
        Self.signposter.emitEvent(
            "MainThreadHitch",
            "duration_ms=\(formattedMS, privacy: .public) source=\(source, privacy: .public)"
        )
        if durationMS >= Self.hangFaultThresholdMS {
            Self.logger.fault(
                "MainThreadHitch severe stall: duration_ms=\(formattedMS, privacy: .public) threshold_ms=100.0 source=\(source, privacy: .public)"
            )
        } else {
            Self.logger.warning(
                "MainThreadHitch detected: duration_ms=\(formattedMS, privacy: .public) threshold_ms=100.0 source=\(source, privacy: .public)"
            )
        }
    }

    private static func shouldReport(
        now: ContinuousClock.Instant,
        lastReportedAt: ContinuousClock.Instant?
    ) -> Bool {
        guard let lastReportedAt else { return true }
        return lastReportedAt.duration(to: now) >= reportThrottleInterval
    }

    private static func milliseconds(from duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0
            + Double(components.attoseconds) / 1_000_000_000_000_000.0
    }
}
#endif

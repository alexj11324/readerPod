import Foundation
import OSLog
#if canImport(MetricKit)
import MetricKit
#endif

/// Apple + X-style out-of-process crash, hang, CPU/disk exception, and launch/hitch/memory
/// diagnostics monitor backed by `MetricKit`.
///
/// Subscribes once at app startup, writes structured `OSLog` entries, and forwards anonymized
/// summary payloads to PostHog via `LiveServicesManager.track(_:properties:)`.
public final class MetricKitDiagnosticsMonitor: NSObject, @unchecked Sendable {
    public static let shared = MetricKitDiagnosticsMonitor()

    private static let logger = Logger(
        subsystem: "app.readerpod.ios",
        category: "MetricKit"
    )

    private let stateLock = NSLock()
    private var isStarted = false

    private override init() {
        super.init()
    }

    /// Registers this monitor with `MXMetricManager.shared` once per process lifetime.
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
            var properties: [String: String] = [
                "app_version": payload.latestApplicationVersion
            ]
            if let metaData = payload.metaData {
                properties["os_version"] = metaData.osVersion
                properties["device_type"] = metaData.deviceType
                properties["app_build"] = metaData.applicationBuildVersion
            }

            if let launchMetrics = payload.applicationLaunchMetrics {
                if let firstDrawMS = averageDurationMilliseconds(
                    from: launchMetrics.histogrammedTimeToFirstDraw
                ) {
                    properties["launch_time_to_first_draw_ms"] = formatMetric(firstDrawMS)
                }
                if let resumeMS = averageDurationMilliseconds(
                    from: launchMetrics.histogrammedApplicationResumeTime
                ) {
                    properties["launch_resume_time_ms"] = formatMetric(resumeMS)
                }
                if let optimizedFirstDrawMS = averageDurationMilliseconds(
                    from: launchMetrics.histogrammedOptimizedTimeToFirstDraw
                ) {
                    properties["launch_optimized_first_draw_ms"] = formatMetric(optimizedFirstDrawMS)
                }
            }

            if let animationMetrics = payload.animationMetrics {
                let hitchRatio = animationMetrics.scrollHitchTimeRatio.value
                properties["scroll_hitch_time_ratio"] = formatMetric(hitchRatio)
            }

            if let memoryMetrics = payload.memoryMetrics {
                let peakMB = memoryMetrics.peakMemoryUsage.converted(to: .megabytes).value
                properties["peak_memory_mb"] = formatMetric(peakMB)
                let avgSuspendedMB = memoryMetrics.averageSuspendedMemory.averageMeasurement
                    .converted(to: .megabytes).value
                properties["avg_suspended_memory_mb"] = formatMetric(avgSuspendedMB)
            }

            Self.logger.info(
                "MetricKit metrics received: version=\(payload.latestApplicationVersion, privacy: .public) peak_mb=\(properties["peak_memory_mb"] ?? "n/a", privacy: .public) hitch=\(properties["scroll_hitch_time_ratio"] ?? "n/a", privacy: .public)"
            )
            forwardToPostHog(event: "ios_metrickit_metrics", properties: properties)
        }
    }

    // MARK: - Diagnostic Payload Processors

    private func processCrashDiagnostics(_ diagnostics: [MXCrashDiagnostic]) {
        for diagnostic in diagnostics {
            let signalValue = diagnostic.signal.map { String($0.intValue) } ?? "unknown"
            let exceptionValue = diagnostic.exceptionType.map { String($0.intValue) } ?? "unknown"
            let termination = sanitizeDiagnosticText(diagnostic.terminationReason) ?? "unknown"
            let appVersion = diagnostic.applicationVersion
            let osVersion = diagnostic.metaData.osVersion

            Self.logger.error(
                "MetricKit crash diagnostic: signal=\(signalValue, privacy: .public) exception=\(exceptionValue, privacy: .public) version=\(appVersion, privacy: .public) os=\(osVersion, privacy: .public)"
            )

            let properties: [String: String] = [
                "diagnostic_kind": "crash",
                "signal": signalValue,
                "exception_type": exceptionValue,
                "termination_reason": termination,
                "app_version": appVersion,
                "os_version": osVersion
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    private func processHangDiagnostics(_ diagnostics: [MXHangDiagnostic]) {
        for diagnostic in diagnostics {
            let durationMS = diagnostic.hangDuration.converted(to: .milliseconds).value
            let formattedMS = formatMetric(durationMS)
            let appVersion = diagnostic.applicationVersion
            let osVersion = diagnostic.metaData.osVersion

            Self.logger.warning(
                "MetricKit hang diagnostic: hang_duration_ms=\(formattedMS, privacy: .public) version=\(appVersion, privacy: .public) os=\(osVersion, privacy: .public)"
            )

            let properties: [String: String] = [
                "diagnostic_kind": "hang",
                "hang_duration_ms": formattedMS,
                "app_version": appVersion,
                "os_version": osVersion
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    private func processCPUExceptionDiagnostics(_ diagnostics: [MXCPUExceptionDiagnostic]) {
        for diagnostic in diagnostics {
            let cpuTimeMS = diagnostic.totalCPUTime.converted(to: .milliseconds).value
            let sampledTimeMS = diagnostic.totalSampledTime.converted(to: .milliseconds).value
            let appVersion = diagnostic.applicationVersion
            let osVersion = diagnostic.metaData.osVersion

            Self.logger.warning(
                "MetricKit CPU exception: cpu_ms=\(self.formatMetric(cpuTimeMS), privacy: .public) sampled_ms=\(self.formatMetric(sampledTimeMS), privacy: .public) version=\(appVersion, privacy: .public)"
            )

            let properties: [String: String] = [
                "diagnostic_kind": "cpu_exception",
                "cpu_time_ms": formatMetric(cpuTimeMS),
                "sampled_time_ms": formatMetric(sampledTimeMS),
                "app_version": appVersion,
                "os_version": osVersion
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    private func processDiskWriteExceptionDiagnostics(
        _ diagnostics: [MXDiskWriteExceptionDiagnostic]
    ) {
        for diagnostic in diagnostics {
            let writesMB = diagnostic.totalWritesCaused.converted(to: .megabytes).value
            let appVersion = diagnostic.applicationVersion
            let osVersion = diagnostic.metaData.osVersion

            Self.logger.warning(
                "MetricKit disk write exception: writes_mb=\(self.formatMetric(writesMB), privacy: .public) version=\(appVersion, privacy: .public)"
            )

            let properties: [String: String] = [
                "diagnostic_kind": "disk_write_exception",
                "disk_writes_mb": formatMetric(writesMB),
                "app_version": appVersion,
                "os_version": osVersion
            ]
            forwardToPostHog(event: "ios_metrickit_diagnostic", properties: properties)
        }
    }

    // MARK: - Helpers

    private func averageDurationMilliseconds(from histogram: MXHistogram<UnitDuration>) -> Double? {
        var weightedSum: Double = 0
        var totalCount: Double = 0
        let enumerator = histogram.bucketEnumerator
        while let bucket = enumerator.nextObject() as? MXHistogramBucket<UnitDuration> {
            let startMS = bucket.bucketStart.converted(to: .milliseconds).value
            let endMS = bucket.bucketEnd.converted(to: .milliseconds).value
            let midpointMS = (startMS + endMS) / 2.0
            let count = Double(bucket.bucketCount)
            weightedSum += midpointMS * count
            totalCount += count
        }
        guard totalCount > 0 else { return nil }
        return weightedSum / totalCount
    }

    private func formatMetric(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private func sanitizeDiagnosticText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(160))
    }
}
#endif

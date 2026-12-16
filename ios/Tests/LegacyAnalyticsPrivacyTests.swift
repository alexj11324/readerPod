import ReaderPodCore
import Testing
@testable import ReaderPod

@Suite("Legacy analytics privacy")
@MainActor
struct LegacyAnalyticsPrivacyTests {
    @Test("Bare domains and aliases are not anonymous author failure metrics")
    func authorFailure() throws {
        let properties = try #require(LiveServicesManager.legacyTelemetryProperties(
            event: "author_feed_load_failed",
            source: [
                "domain": "private.example.org", "author": "Reader", "site": "private.example.org",
                "http_status": 404, "error_category": "private.example.org"
            ]
        ))
        #expect(Set(properties.keys) == ["http_status", "error_category"])
        #expect(properties["http_status"] == .int(404))
        #expect(properties["error_category"] == .string("redacted_diagnostic"))
        #expect(LiveServicesManager.legacyTelemetryProperties(
            event: "private.example.org", source: ["http_status": 404]
        ) == nil)
    }

    @Test("Consent to metrics is not consent to share voice, title or topic choices")
    func productOutcomes() throws {
        let voice = try #require(LiveServicesManager.legacyTelemetryProperties(
            event: "tts_synthesis_failed", source: [
                "voice_id": "private-nickname", "provider": "private.example.org",
                "title": "Test title", "attempt": 1, "error_category": "offline"
            ]
        ))
        #expect(voice == ["error_category": .string("offline"), "attempt": .int(1)])
        let signal = try #require(LiveServicesManager.legacyTelemetryProperties(
            event: "discover_signal_sent", source: ["section": "health", "signal": "save"]
        ))
        #expect(signal == ["signal": .string("save")])
        #expect(LiveServicesManager.legacyTelemetryProperties(
            event: "discover_signal_sent", source: ["signal": "private.example.org"]
        ) == nil)
    }

    @Test("MetricKit permits closed aggregates, never raw crash text or malformed measurements")
    func diagnostics() throws {
        let metrics = try #require(LiveServicesManager.legacyTelemetryProperties(
            event: "ios_metrickit_diagnostic",
            source: [
                "device_type": "Personal device", "termination_reason": "private.example.org",
                "diagnostic_kind": "hang", "sample_count": "2", "peak_memory_mb": "nan",
                "cpu_time_ms": "secret.example.org", "signal": "-1"
            ]
        ))
        #expect(metrics == [
            "termination_reason": .string("redacted_diagnostic"),
            "diagnostic_kind": .string("hang"),
            "sample_count": .string("2"),
        ])
    }
}

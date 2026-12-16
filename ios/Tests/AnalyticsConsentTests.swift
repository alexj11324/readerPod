import Foundation
import ReaderPodCore
import Testing
@testable import ReaderPod

@Suite("Optional diagnostics permission")
@MainActor
struct AnalyticsConsentTests {
    @Test("Prior opt-in plus queued synthetic event cannot start collection after upgrade")
    func priorOptInAndQueueRemainInert() throws {
        let name = "readerpod-closed-setup-\(UUID().uuidString)"
        let prior = try #require(UserDefaults(suiteName: name))
        defer { prior.removePersistentDomain(forName: name) }
        AnalyticsConsent.update(true, in: prior)
        // A harmless fixture, not SDK storage. This test never constructs
        // PostHog or a real network client, even if the gate regresses.
        let queued = Data(#"{"event":"readerpod_test_marker","properties":{}}"#.utf8)
        prior.set(queued, forKey: "synthetic-queue")
        var started = 0
        var attempts = 0
        func syntheticStart(_ defaults: UserDefaults) {
            started += 1
            if defaults.data(forKey: "synthetic-queue") == queued { attempts += 1 }
        }
        for _ in 0..<2 {
            let reopened = try #require(UserDefaults(suiteName: name))
            #expect(AnalyticsConsent.isGranted(in: reopened))
            LiveServicesManager.authorizeOptionalAnalytics(in: reopened) { syntheticStart(reopened) }
            #expect(started == 0 && attempts == 0)
            #expect(reopened.data(forKey: "synthetic-queue") == queued)
        }
        // Positive control for the detached witness, not a real SDK start.
        syntheticStart(prior)
        #expect(started == 1 && attempts == 1)
    }

    @Test("Unavailable SDK does not start, change saved choices, or supply feature flags")
    func heldSDKDoesNotReplaceLocalFlags() throws {
        let name = "readerpod-analytics-gate-\(UUID().uuidString)"
        let first = try #require(UserDefaults(suiteName: name))
        defer { first.removePersistentDomain(forName: name) }
        AnalyticsConsent.update(true, in: first)
        let second = try #require(UserDefaults(suiteName: name))
        #expect(AnalyticsConsent.isGranted(in: second))
        #expect(!LiveServicesManager.isOptionalAnalyticsAvailable)
        #expect(!LiveServicesManager.isTelemetryEnabled)
        #expect(!AnalyticsConsent.effective(in: second, available: LiveServicesManager.isOptionalAnalyticsAvailable))
        LiveServicesManager.reloadFeatureFlags()
        for key in ReaderPodFeatureFlag.allCases {
            #expect(LiveServicesManager.isFeatureEnabled(key) == key.defaultValue)
        }
        #expect(AnalyticsConsent.isGranted(in: second))
    }

    @Test("A fresh device and all legacy preferences require a positive opt-in")
    func optInMustBeAffirmative() throws {
        let suite = "readerpod-test-analytics-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!AnalyticsConsent.isGranted(in: defaults))
        for old in [true, false] {
            defaults.set(old, forKey: "readerpod.telemetry.opted_out")
            #expect(!AnalyticsConsent.isGranted(in: defaults))
        }
        AnalyticsConsent.update(true, in: defaults)
        #expect(AnalyticsConsent.isGranted(in: defaults))
        AnalyticsConsent.update(false, in: defaults)
        #expect(!AnalyticsConsent.isGranted(in: defaults))
        defaults.removePersistentDomain(forName: suite)
        #expect(!AnalyticsConsent.isGranted(in: defaults))
    }

    @Test("Relaunch after withdrawal does not enable diagnostics")
    func withdrawalSurvivesRelaunch() throws {
        let name = "readerpod-analytics-restart-\(UUID().uuidString)"
        let first = try #require(UserDefaults(suiteName: name))
        defer { first.removePersistentDomain(forName: name) }
        AnalyticsConsent.update(true, in: first)
        let second = try #require(UserDefaults(suiteName: name))
        #expect(AnalyticsConsent.isGranted(in: second))
        AnalyticsConsent.update(false, in: second)
        let reopened = try #require(UserDefaults(suiteName: name))
        #expect(!AnalyticsConsent.isGranted(in: reopened))
    }

    @Test("Unavailable analytics never start from an earlier affirmative choice")
    func unavailableDoesNotReusePriorOptIn() throws {
        let name = "readerpod-analytics-held-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        AnalyticsConsent.update(true, in: defaults)
        #expect(AnalyticsConsent.isGranted(in: defaults))
        #expect(!AnalyticsConsent.effective(in: defaults, available: false))
        #expect(!LiveServicesManager.isOptionalAnalyticsAvailable)
        #expect(!LiveServicesManager.isTelemetryEnabled)
    }

    @Test("Optional analytics are not permission to capture notifications or infer location")
    func telemetryBoundary() {
        let config = LiveServicesManager.analyticsConfiguration(
            projectToken: "fixture-only", host: "https://example.invalid"
        )
        #expect(!config.enableSwizzling)
        #expect(!config.captureApplicationLifecycleEvents)
        #expect(!config.captureScreenViews)
        #expect(!config.sendFeatureFlagEvent)
        #expect(config.disableGeoIp)
        #expect(!config.capturePushNotificationSubscriptions)
        #expect(!config.capturePushNotificationOpened)
        #expect(!config.sessionReplay)
        #expect(!config.surveys)
        #expect(config.errorTrackingConfig.autoCapture)
    }
}

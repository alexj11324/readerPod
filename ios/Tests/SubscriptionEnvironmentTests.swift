import Foundation
@testable import ReaderPod
import ReaderPodCore
import RevenueCat
import StoreKit
import XCTest

@MainActor
final class SubscriptionEnvironmentTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entitlement(
        _ id: String, _ tier: SubscriptionTier, sandbox: Bool, days: Double = 7, store: Store = .appStore
    ) -> EntitlementInfo {
        EntitlementInfo(
            identifier: id, isActive: true, willRenew: true, periodType: .normal,
            expirationDate: now.addingTimeInterval(days * 86_400), store: store,
            productIdentifier: tier == .pro ? ReaderPodSubscriptionCatalog.proMonthlyProductID :
                ReaderPodSubscriptionCatalog.plusMonthlyProductID,
            isSandbox: sandbox, ownershipType: .purchased, verification: .verified
        )
    }

    private func info(
        _ receipts: [EntitlementInfo], verification: RevenueCat.VerificationResult = .verified
    ) -> CustomerInfo {
        CustomerInfo(
            entitlements: EntitlementInfos(
                entitlements: Dictionary(uniqueKeysWithValues: receipts.map { ($0.identifier, $0) }),
                verification: verification
            ),
            requestDate: now, firstSeen: now, originalAppUserId: "readerpod-fixture"
        )
    }

    func testRestoreUsesOnlyCurrentStoreAndCorrectRenewal() {
        // The real RevenueCat environment detector is the oracle, so this fixture also works on a device.
        let sandbox = entitlement("probe", .pro, sandbox: true).isActiveInCurrentEnvironment
        let wrongStore = entitlement("pro", .pro, sandbox: !sandbox, days: 1)
        let currentPlus = entitlement("plus", .plus, sandbox: sandbox, days: 30)
        let mixed = info([wrongStore, currentPlus])
        XCTAssertEqual(mixed.entitlements.activeInAnyEnvironment.count, 2)
        let result = LiveServicesManager.subscriptionVerification(from: mixed, allowingFree: false, testStore: false)
        XCTAssertEqual(result?.tier, .plus)
        XCTAssertEqual(result?.expiresAt, currentPlus.expirationDate)
        XCTAssertNil(LiveServicesManager.subscriptionVerification(from: info([wrongStore]), allowingFree: false, testStore: false))
        XCTAssertEqual(
            LiveServicesManager.subscriptionVerification(from: info([wrongStore]), allowingFree: true, testStore: false)?.tier, .free
        )
        let pro = entitlement("pro", .pro, sandbox: sandbox, days: 7)
        let verifiedPro = LiveServicesManager.subscriptionVerification(
            from: info([currentPlus, pro]), allowingFree: false, testStore: false
        )
        XCTAssertEqual(verifiedPro?.expiresAt, pro.expirationDate)
        XCTAssertEqual(verifiedPro?.tier, .pro)
    }

    func testProductIdentifierCannotElevateOrReplaceTheActiveEntitlement() {
        let sandbox = entitlement("probe", .pro, sandbox: true).isActiveInCurrentEnvironment
        let plusOnProSKU = entitlement("plus", .pro, sandbox: sandbox, days: 12)
        let plus = LiveServicesManager.subscriptionVerification(from: info([plusOnProSKU]), allowingFree: false, testStore: false)
        XCTAssertEqual(plus?.tier, .plus)
        XCTAssertEqual(plus?.expiresAt, plusOnProSKU.expirationDate)

        let unrelated = entitlement("other", .pro, sandbox: sandbox)
        XCTAssertNil(LiveServicesManager.subscriptionVerification(from: info([unrelated]), allowingFree: false, testStore: false))
    }

    #if DEBUG
    func testOnlyDebugTestStoreRecognizesIsolatedSandboxEntitlements() {
        let devPro = entitlement("dev_pro", .pro, sandbox: true, days: 7, store: .testStore)
        let devPlus = entitlement("dev_plus", .plus, sandbox: true, days: 30, store: .testStore)
        let verified = LiveServicesManager.subscriptionVerification(
            from: info([devPro, devPlus]), allowingFree: false, testStore: true
        )
        XCTAssertEqual(verified?.tier, .pro)
        XCTAssertEqual(verified?.expiresAt, devPro.expirationDate)
        let plusOnly = LiveServicesManager.subscriptionVerification(
            from: info([devPlus]), allowingFree: false, testStore: true
        )
        XCTAssertEqual(plusOnly?.tier, .plus)
        XCTAssertEqual(plusOnly?.expiresAt, devPlus.expirationDate)
        // Test Store entitlements never authorize the production App Store path.
        XCTAssertNil(LiveServicesManager.subscriptionVerification(
            from: info([devPro, devPlus]), allowingFree: false, testStore: false
        ))
        // App Store, non-sandbox, or unrelated Test Store entitlements resolve to Free instead of trapping in `.unavailable`.
        let unexpected = [
            entitlement("pro", .pro, sandbox: true),
            entitlement("dev_pro", .pro, sandbox: true),
            entitlement("dev_plus", .plus, sandbox: false, store: .testStore),
            entitlement("legacy_beta", .pro, sandbox: true, store: .testStore)
        ]
        XCTAssertEqual(LiveServicesManager.subscriptionVerification(
            from: info(unexpected), allowingFree: true, testStore: true
        )?.tier, .free)
        XCTAssertNil(LiveServicesManager.subscriptionVerification(
            from: info(unexpected), allowingFree: false, testStore: true
        ))
        // Server verification is still mandatory for Test Store answers.
        XCTAssertNil(LiveServicesManager.subscriptionVerification(
            from: info([devPro], verification: .notRequested), allowingFree: true, testStore: true
        ))
    }
    #endif

    func testCheckoutBlockCopyIsActionableForEveryReason() {
        let blocks: [LiveServicesManager.CheckoutBlock] = [.signInRequired, .existingStoreKitSubscription, .unverified]
        for block in blocks {
            XCTAssertFalse(block.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(block.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(block.title.localizedCaseInsensitiveContains("check subscription status"))
        }
        // Every checkout block reason must surface distinct, reason-specific guidance (no generic collapse).
        XCTAssertEqual(Set(blocks.map(\.title)).count, blocks.count, "Each CheckoutBlock reason must have a distinct title")
        XCTAssertEqual(Set(blocks.map(\.message)).count, blocks.count, "Each CheckoutBlock reason must have a distinct message")

        // When running under an English locale, confirm semantic intent without locking exact punctuation/casing.
        if Locale.preferredLanguages.first?.lowercased().hasPrefix("en") ?? true {
            XCTAssertTrue(LiveServicesManager.CheckoutBlock.signInRequired.title.localizedCaseInsensitiveContains("sign in"))
            XCTAssertTrue(LiveServicesManager.CheckoutBlock.existingStoreKitSubscription.message.localizedCaseInsensitiveContains("restore"))
        }
    }

    func testUnverifiedOrDeviceOnlyCustomerIsNotProofOfAnAccountSubscription() {
        for verification in [RevenueCat.VerificationResult.notRequested, .failed, .verifiedOnDevice] {
            XCTAssertNil(LiveServicesManager.subscriptionVerification(from: info([], verification: verification), allowingFree: true))
        }
    }

    func testRevenueCatConfigurationExplicitlyRequestsServerEntitlementVerification() {
        let key = "appl_fixture"
        let config = LiveServicesManager.makeRevenueCatConfiguration(apiKey: key)
        XCTAssertEqual(
            config,
            Configuration.Builder(withAPIKey: key)
                .with(entitlementVerificationMode: .informational)
                .build()
        )
        XCTAssertNotEqual(
            config,
            Configuration.Builder(withAPIKey: key)
                .with(entitlementVerificationMode: .disabled)
                .build()
        )
    }

    func testDebugEndpointRequiresExplicitNonproductionConfiguration() {
        for raw in [nil, "", "/v1", "$(API_BASE_URL)", "http://test.example/v1",
                    "https://user:pass@test.example/v1", "https://GETREADERPOD.APP./v1",
                    "https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1"] {
            let base = LiveServicesManager.productAPIEndpoint(raw, isDebug: true)
            XCTAssertEqual(base.scheme, "readerpod-unconfigured")
            let endpoint = base.appendingPathComponent("discover/feed")
            XCTAssertFalse(ReaderPodProductRequest(baseURL: base).isAPILocation(endpoint))
        }
        let development = "https://preview.test.example/v1"
        let production = "https://getreaderpod.app/v1"
        XCTAssertEqual(LiveServicesManager.productAPIEndpoint(development, isDebug: true).absoluteString, development)
        XCTAssertEqual(LiveServicesManager.productAPIEndpoint(production, isDebug: false).absoluteString, production)
        XCTAssertEqual(LiveServicesManager.productAPIEndpoint(nil, isDebug: false).scheme, "readerpod-unconfigured")
    }

    func testFeatureFlagRefreshReplacesValuesAndPayloadsBeforeMainThreadCompletion() async {
        let cache = LiveServicesManager.FeatureFlagCache()
        let keys = ReaderPodFeatureFlag.allCases.map(\.rawValue)
        typealias Batch = [String: (value: Bool?, payload: Data?)]

        func refresh(_ batch: Batch) async {
            await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
                cache.refresh(read: { key in
                    XCTAssertFalse(Thread.isMainThread, key)
                    return (batch[key]?.value, batch[key]?.payload)
                }) {
                    XCTAssertTrue(Thread.isMainThread)
                    for key in keys {
                        let expectedValue = batch[key]?.value.map(FeatureFlagValue.bool)
                        XCTAssertEqual(cache.snapshot.rawFlagValue(forKey: key), expectedValue, key)
                        XCTAssertEqual(cache.snapshot.rawPayloadData(forKey: key), batch[key]?.payload, key)
                    }
                    completion.resume()
                }
            }
        }

        var full: Batch = [:]
        for key in keys {
            full[key] = (true, Data("{\"\(key)\":0}".utf8))
        }
        await refresh(full)
        for parity in [0, 1] {
            var batch: Batch = [:]
            for (index, key) in keys.enumerated() {
                batch[key] = index % 2 == parity ? (false, nil) : (nil, Data("{\"\(key)\":1}".utf8))
            }
            await refresh(batch)
        }
        await refresh([:])
    }

    func testExplicitCampaignDoesNotFallBackToAnUnrelatedOffering() {
        let current = Offering(identifier: "current", serverDescription: "", availablePackages: [], webCheckoutUrl: nil)
        let sale = Offering(identifier: "sale", serverDescription: "", availablePackages: [], webCheckoutUrl: nil)
        let available = ["sale": sale, "current": current]
        XCTAssertNil(LiveServicesManager.promotionalOffering(named: "removed", available: available, current: current))
        XCTAssertEqual(LiveServicesManager.promotionalOffering(named: nil, available: available, current: current)?.identifier, "current")
        XCTAssertEqual(LiveServicesManager.promotionalOffering(named: "sale", available: available, current: current)?.identifier, "sale")
    }

    func testStoreKitEvidenceCannotCrossEnvironment() {
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: false))
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: false))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: false))
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: true))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: true))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: true))
    }

    func testAutomatedTestsAndPreviewsSuppressLivePostHogTelemetry() async {
        // Production/ordinary app launch without test/preview markers allows telemetry setup.
        XCTAssertFalse(
            LiveServicesManager.shouldSuppressTelemetryInProcess(
                environment: [:],
                arguments: ["/Applications/ReaderPod.app/ReaderPod"],
                hasXCTestClass: false
            )
        )

        // Any XCTest, UI test / acceptance screen, or Xcode Preview marker must suppress live telemetry.
        XCTAssertTrue(
            LiveServicesManager.shouldSuppressTelemetryInProcess(
                environment: [:],
                arguments: ["/Applications/ReaderPod.app/ReaderPod"],
                hasXCTestClass: true
            )
        )
        for envKey in [
            "XCTestConfigurationFilePath",
            "XCTestBundlePath",
            "XCTestSessionIdentifier",
            "XCInjectBundleInto",
            "READERPOD_TEST_DIRECTORY_PORT",
            "READERPOD_UI_DISCOVER_FEED"
        ] {
            XCTAssertTrue(
                LiveServicesManager.shouldSuppressTelemetryInProcess(
                    environment: [envKey: "1"],
                    arguments: ["ReaderPod"],
                    hasXCTestClass: false
                ),
                "Expected suppression for environment key \(envKey)"
            )
        }
        XCTAssertTrue(
            LiveServicesManager.shouldSuppressTelemetryInProcess(
                environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
                arguments: ["ReaderPod"],
                hasXCTestClass: false
            )
        )
        for arg in ["--acceptance-screen", "--marketing-mode", "--uitesting", "-uitesting"] {
            XCTAssertTrue(
                LiveServicesManager.shouldSuppressTelemetryInProcess(
                    environment: [:],
                    arguments: ["ReaderPod", arg],
                    hasXCTestClass: false
                ),
                "Expected suppression for launch argument \(arg)"
            )
        }

        // Suppressed emitter configuration drops events without hitting any sink; unsuppressed allows them.
        final class SpySink: ReliabilityTelemetrySink, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var events: [String] = []
            func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
                lock.withLock { events.append(event) }
            }
        }
        let suppressedSink = SpySink()
        let suppressedEmitter = ReliabilityTelemetryEmitter(
            sink: suppressedSink,
            configuration: LiveServicesManager.makeReliabilityTelemetryConfiguration(
                suppressed: true,
                deliverSynchronously: true
            )
        )
        XCTAssertFalse(
            suppressedEmitter.recordDiscoverRefreshCompleted(
                outcome: .failed,
                durationMS: 1,
                trigger: "unit_test",
                isForced: false,
                itemCount: 0,
                errorCategory: .http401,
                networkState: .online
            )
        )
        XCTAssertTrue(suppressedSink.events.isEmpty)
        XCTAssertEqual(suppressedEmitter.diagnosticsSnapshot().droppedForOptOutCount, 1)

        let liveSink = SpySink()
        let liveEmitter = ReliabilityTelemetryEmitter(
            sink: liveSink,
            configuration: LiveServicesManager.makeReliabilityTelemetryConfiguration(
                suppressed: false,
                deliverSynchronously: true
            )
        )
        XCTAssertTrue(
            liveEmitter.recordDiscoverRefreshCompleted(
                outcome: .success,
                durationMS: 12,
                trigger: "manual",
                isForced: true,
                itemCount: 1,
                errorCategory: .none,
                networkState: .online
            )
        )
        XCTAssertEqual(liveSink.events, ["discover_refresh_completed"])

        // In the live XCTest host process, configureIfNeeded() must leave PostHog unconfigured
        // and keep both the capture gate closed and live reliability emission at zero.
        let optOutKey = "readerpod.telemetry.opted_out"
        let hadOptOut = UserDefaults.standard.object(forKey: optOutKey) != nil
        let previousOptOut = UserDefaults.standard.bool(forKey: optOutKey)
        defer {
            if hadOptOut {
                UserDefaults.standard.set(previousOptOut, forKey: optOutKey)
            } else {
                UserDefaults.standard.removeObject(forKey: optOutKey)
            }
        }

        LiveServicesManager.configureIfNeeded()
        XCTAssertFalse(LiveServicesManager.isPostHogConfigured)
        LiveServicesManager.setTelemetryEnabled(true)
        XCTAssertFalse(LiveServicesManager.isPostHogConfigured)
        LiveServicesManager.track("discover_refresh_completed", properties: ["outcome": "failed"])
        let gateState = await LiveServicesManager.postHogCaptureGateSnapshot()
        XCTAssertFalse(gateState.configured)
        XCTAssertFalse(gateState.enabled)
        XCTAssertEqual(LiveServicesManager.reliabilityTelemetry.diagnosticsSnapshot().emittedCount, 0)
    }
}

extension SubscriptionEnvironmentTests {
    func testTierAndRenewalDateDependOnlyOnActiveEntitlementsInTheCurrentStore() {
        let sandbox = entitlement("probe", .pro, sandbox: true).isActiveInCurrentEnvironment
        for mask in 0..<32 {
            let proActive = mask & 1 != 0
            let plusActive = mask & 2 != 0
            let unrelatedActive = mask & 4 != 0
            let swappedProducts = mask & 8 != 0
            let allowFree = mask & 16 != 0
            let pro = entitlement("pro", swappedProducts ? .plus : .pro, sandbox: proActive ? sandbox : !sandbox, days: 4)
            let plus = entitlement("plus", swappedProducts ? .pro : .plus, sandbox: plusActive ? sandbox : !sandbox, days: 30)
            let extra = entitlement("legacy", .pro, sandbox: unrelatedActive ? sandbox : !sandbox, days: 60)
            for entries in [[pro, plus, extra], [plus, extra, pro], [extra, pro, plus]] {
                let result = LiveServicesManager.subscriptionVerification(
                    from: info(entries), allowingFree: allowFree, testStore: false
                )
                if proActive || plusActive {
                    XCTAssertEqual(result?.tier, proActive ? .pro : .plus)
                    XCTAssertEqual(result?.expiresAt, proActive ? pro.expirationDate : plus.expirationDate)
                } else if allowFree && !unrelatedActive {
                    XCTAssertEqual(result?.tier, .free)
                } else {
                    XCTAssertNil(result)
                }
            }
        }
    }
}

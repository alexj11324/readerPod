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
        _ id: String, _ tier: SubscriptionTier, sandbox: Bool, days: Double = 7
    ) -> EntitlementInfo {
        EntitlementInfo(
            identifier: id, isActive: true, willRenew: true, periodType: .normal,
            expirationDate: now.addingTimeInterval(days * 86_400), store: .appStore,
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
        let result = LiveServicesManager.subscriptionVerification(from: mixed, allowingFree: false)
        XCTAssertEqual(result?.tier, .plus)
        XCTAssertEqual(result?.expiresAt, currentPlus.expirationDate)
        XCTAssertNil(LiveServicesManager.subscriptionVerification(from: info([wrongStore]), allowingFree: false))
        XCTAssertEqual(LiveServicesManager.subscriptionVerification(from: info([wrongStore]), allowingFree: true)?.tier, .free)
        let pro = entitlement("pro", .pro, sandbox: sandbox, days: 7)
        let verifiedPro = LiveServicesManager.subscriptionVerification(from: info([currentPlus, pro]), allowingFree: false)
        XCTAssertEqual(verifiedPro?.expiresAt, pro.expirationDate)
        XCTAssertEqual(verifiedPro?.tier, .pro)
    }

    func testProductIdentifierCannotElevateOrReplaceTheActiveEntitlement() {
        let sandbox = entitlement("probe", .pro, sandbox: true).isActiveInCurrentEnvironment
        let plusOnProSKU = entitlement("plus", .pro, sandbox: sandbox, days: 12)
        let plus = LiveServicesManager.subscriptionVerification(from: info([plusOnProSKU]), allowingFree: false)
        XCTAssertEqual(plus?.tier, .plus)
        XCTAssertEqual(plus?.expiresAt, plusOnProSKU.expirationDate)

        let unrelated = entitlement("other", .pro, sandbox: sandbox)
        XCTAssertNil(LiveServicesManager.subscriptionVerification(from: info([unrelated]), allowingFree: false))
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

    func testStoreKitEvidenceCannotCrossEnvironment() {
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: false))
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: false))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: false))
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: true))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: true))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: true))
    }
}

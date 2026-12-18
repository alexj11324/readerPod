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

    func testUnverifiedOrDeviceOnlyCustomerIsNotProofOfAnAccountSubscription() {
        for verification in [RevenueCat.VerificationResult.notRequested, .failed, .verifiedOnDevice] {
            XCTAssertNil(LiveServicesManager.subscriptionVerification(from: info([], verification: verification), allowingFree: true))
        }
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
}

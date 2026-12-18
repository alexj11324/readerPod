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

    func testStoreKitEvidenceCannotCrossEnvironment() {
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: false))
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: false))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: false))
        XCTAssertFalse(LiveServicesManager.matchesStoreEnvironment(.production, isSandbox: true))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.sandbox, isSandbox: true))
        XCTAssertTrue(LiveServicesManager.matchesStoreEnvironment(.xcode, isSandbox: true))
    }

    private func billingProduct(
        _ sku: String,
        amount: Decimal = 120,
        currency: String? = "CAD",
        period: RevenueCat.SubscriptionPeriod? = .init(value: 1, unit: .year)
    ) -> StoreProduct {
        var product = TestStoreProduct(
            localizedTitle: "Pricing fixture", price: amount, currencyCode: currency ?? "CAD",
            localizedPriceString: "CA$120", productIdentifier: sku, productType: .autoRenewableSubscription,
            localizedDescription: "", subscriptionPeriod: period, locale: Locale(identifier: "en_CA")
        )
        product.currencyCode = currency
        return product.toStoreProduct()
    }

    func testCurrentOfferingMatchesStoreProductAndIntervalInsteadOfPackageLabel() {
        let catalog = ReaderPodSubscriptionCatalog.self
        let misleadingAlias = Package(
            identifier: "$rc_annual", packageType: .annual, storeProduct: billingProduct(catalog.plusAnnualProductID),
            presentedOfferingContext: .init(offeringIdentifier: "fixture"), webCheckoutUrl: nil
        )
        let incorrectPeriod = Package(
            identifier: "pro_new_placeholder", packageType: .custom,
            storeProduct: billingProduct(catalog.proAnnualProductID, period: .init(value: 1, unit: .month)),
            presentedOfferingContext: .init(offeringIdentifier: "fixture"), webCheckoutUrl: nil
        )
        let pro = Package(
            identifier: "storefront_campaign", packageType: .custom,
            storeProduct: billingProduct(catalog.proAnnualProductID),
            presentedOfferingContext: .init(offeringIdentifier: "fixture"), webCheckoutUrl: nil
        )
        XCTAssertNil(ProPaywallView.matchingPackage(catalog.proAnnualProductID, .annual, in: [misleadingAlias, incorrectPeriod]))
        XCTAssertEqual(
            ProPaywallView.matchingPackage(catalog.proAnnualProductID, .annual, in: [misleadingAlias, incorrectPeriod, pro])?.identifier,
            pro.identifier
        )
    }

    func testMonthlyEquivalentAndSavingsDoNotGuessTheStoreCurrency() {
        let catalog = ReaderPodSubscriptionCatalog.self
        let annual = billingProduct(catalog.proAnnualProductID)
        let noCurrency = billingProduct(catalog.proAnnualProductID, currency: nil)
        let cadMonthly = billingProduct(catalog.proMonthlyProductID, amount: 20, period: .init(value: 1, unit: .month))
        let usdMonthly = billingProduct(catalog.proMonthlyProductID, amount: 20, currency: "USD")

        XCTAssertNotNil(annual.localizedPricePerMonth)
        XCTAssertEqual(ProPaywallView.formattedMonthlyEquivalent(for: annual), annual.localizedPricePerMonth)
        XCTAssertNil(ProPaywallView.formattedMonthlyEquivalent(for: noCurrency))
        XCTAssertEqual(ProPaywallView.formattedSavingsBadge(annual: annual, monthly: cadMonthly), "Save 50%")
        XCTAssertNil(ProPaywallView.formattedSavingsBadge(annual: annual, monthly: usdMonthly))
        XCTAssertNil(ProPaywallView.formattedSavingsBadge(annual: noCurrency, monthly: cadMonthly))
    }
}
